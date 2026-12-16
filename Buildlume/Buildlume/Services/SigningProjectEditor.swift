import Foundation

struct SigningChange: Codable, Identifiable, Sendable {
    var id: UUID = UUID()
    var file: URL
    var target: String
    var configuration: String
    var previousTeam: String
    var newTeam: String
    var platformName: String?
    var settingKey: String?
    var before: Data
    var after: Data

    var backup: URL {
        AppPaths.supportURL.appendingPathComponent("Signing Backups", isDirectory: true)
            .appendingPathComponent(id.uuidString + ".json")
    }

    func matches(_ resolved: ResolvedTarget) -> Bool {
        guard let path = resolved.settings["PROJECT_FILE_PATH"] else { return false }
        let projectFile = URL(fileURLWithPath: path).appendingPathComponent("project.pbxproj")
        return target == resolved.target && configuration == resolved.configuration
            && (platformName == nil || platformName == resolved.settings["PLATFORM_NAME"])
            && file.resolvingSymlinksInPath() == projectFile.resolvingSymlinksInPath()
    }
}

enum SigningProjectEditor {
    private static let supportedSDKs: Set<String> = ["iphoneos", "iphonesimulator", "macosx"]

    static func preview(_ target: ResolvedTarget, team: String) throws -> SigningChange {
        guard target.signingStyle == "Automatic", target.profile.isEmpty,
              !team.isEmpty, team != target.team,
              team.range(of: #"^[A-Z0-9]{10}$"#, options: .regularExpression) != nil,
              let project = target.settings["PROJECT_FILE_PATH"], project.hasSuffix(".xcodeproj") else {
            throw BuildError.generic("Choose a different compatible team for an automatically signed target.")
        }
        guard let sdk = target.settings["PLATFORM_NAME"], supportedSDKs.contains(sdk),
              sdk != "macosx" || (target.settings["SUPPORTS_MACCATALYST"] != "YES"
                                  && target.settings["IS_MACCATALYST"] != "YES") else {
            throw BuildError.generic("Xcode must isolate the signing SDK before Buildlume can edit this target. Use Xcode for shared macOS and Mac Catalyst settings.")
        }
        let bundle = URL(fileURLWithPath: project)
        let root = bundle.deletingLastPathComponent()
        let fm = FileManager.default
        guard !["project.yml", "project.yaml", "Project.swift", "Workspace.swift", "CMakeLists.txt", "BUILD", "BUILD.bazel", "Tuist"]
            .contains(where: { fm.fileExists(atPath: root.appendingPathComponent($0).path) }) else {
            throw BuildError.generic("This project may be generated. Update its signing settings in the generator’s source configuration.")
        }
        let file = bundle.appendingPathComponent("project.pbxproj")
        let original = try Data(contentsOf: file)
        let replacement = try changed(original, target: target.target, configuration: target.configuration, sdk: sdk, team: team)
        return SigningChange(file: file, target: target.target, configuration: target.configuration,
                             previousTeam: target.team, newTeam: team, platformName: sdk, settingKey: teamKey(for: sdk),
                             before: original, after: replacement)
    }

    private static func teamKey(for sdk: String) -> String { "DEVELOPMENT_TEAM[sdk=\(sdk)*]" }

    static func changed(_ data: Data, target: String, configuration: String, sdk: String, team: String) throws -> Data {
        guard supportedSDKs.contains(sdk), team.range(of: #"^[A-Z0-9]{10}$"#, options: .regularExpression) != nil,
              let text = String(data: data, encoding: .utf8),
              let root = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let objects = root["objects"] as? [String: [String: Any]] else {
            throw BuildError.generic("Buildlume could not read this Xcode project format.")
        }
        let targets = objects.values.filter { $0["isa"] as? String == "PBXNativeTarget" && $0["name"] as? String == target }
        guard targets.count == 1, let list = targets.first?["buildConfigurationList"] as? String,
              let configs = objects[list]?["buildConfigurations"] as? [String] else {
            throw BuildError.generic("The native target could not be identified uniquely.")
        }
        let matching = configs.filter { objects[$0]?["name"] as? String == configuration }
        guard matching.count == 1, let config = matching.first,
              config.range(of: #"^[A-Fa-f0-9]{24}$"#, options: .regularExpression) != nil,
              let entry = objects[config], let settings = entry["buildSettings"] as? [String: Any] else {
            throw BuildError.generic("The target configuration could not be identified uniquely.")
        }
        let allowedConditions = Set(supportedSDKs.map(teamKey(for:)))
        guard !settings.keys.contains(where: { $0.hasPrefix("DEVELOPMENT_TEAM[") && !allowedConditions.contains($0) }) else {
            throw BuildError.generic("This target uses additional team conditions. Edit those settings in Xcode.")
        }
        let key = teamKey(for: sdk)
        let quotedKey = "\"\(key)\""
        let expression = try NSRegularExpression(pattern:
            #"(?ms)^([ \t]*)"# + config + #"(?:\s*/\*[^\r\n]*?\*/)?\s*=\s*\{.*?^\1\};"#)
        let all = NSRange(text.startIndex..., in: text)
        let matches = expression.matches(in: text, range: all)
        guard matches.count == 1, let block = Range(matches[0].range, in: text),
              let body = text[block].range(of: "buildSettings = {") else {
            throw BuildError.generic("The project structure requires editing in Xcode.")
        }
        var changed = text
        if settings[key] != nil {
            let keyPattern = NSRegularExpression.escapedPattern(for: quotedKey)
            let assignment = try NSRegularExpression(pattern: #"(?m)^([ \t]*"# + keyPattern + #"\s*=\s*)[^;\r\n]*;"#)
            let blockString = String(text[block])
            let replacements = assignment.matches(in: blockString, range: NSRange(blockString.startIndex..., in: blockString))
            guard replacements.count == 1,
                  let match = Range(replacements[0].range, in: blockString),
                  let prefix = Range(replacements[0].range(at: 1), in: blockString) else {
                throw BuildError.generic("The existing team override could not be isolated.")
            }
            var adjusted = blockString
            adjusted.replaceSubrange(match, with: String(blockString[prefix]) + team + ";")
            changed.replaceSubrange(block, with: adjusted)
        } else {
            changed.insert(contentsOf: "\n\t\t\t\t" + quotedKey + " = " + team + ";", at: body.upperBound)
        }
        var expectedSettings = settings
        expectedSettings[key] = team
        var expectedEntry = entry
        expectedEntry["buildSettings"] = expectedSettings
        var expectedObjects = objects
        expectedObjects[config] = expectedEntry
        var expectedRoot = root
        expectedRoot["objects"] = expectedObjects
        let bytes = Data(changed.utf8)
        guard let newRoot = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
              NSDictionary(dictionary: expectedRoot).isEqual(to: newRoot) else {
            throw BuildError.generic("The edited project failed structural validation.")
        }
        return bytes
    }

    @MainActor
    static func apply(_ change: SigningChange, verify: () async throws -> Bool) async throws {
        guard try Data(contentsOf: change.file) == change.before else {
            throw BuildError.generic("The project changed since the preview. Inspect it again.")
        }
        try FileManager.default.createDirectory(at: change.backup.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(change).write(to: change.backup, options: .withoutOverwriting)
        try change.after.write(to: change.file, options: .atomic)
        do {
            guard try await verify() else { throw BuildError.generic("Xcode did not resolve the requested team for this target and configuration.") }
        } catch {
            try rollback(change)
            throw error
        }
    }

    static func rollback(_ change: SigningChange) throws {
        guard try Data(contentsOf: change.file) == change.after else {
            throw BuildError.generic("The file changed after applying the team. Restore selectively from the saved backup.")
        }
        try change.before.write(to: change.file, options: .atomic)
    }

    static func latestBackup(for target: ResolvedTarget) async -> SigningChange? {
        await Task.detached(priority: .utility) {
            guard let path = target.settings["PROJECT_FILE_PATH"] else { return nil }
            let file = URL(fileURLWithPath: path).appendingPathComponent("project.pbxproj")
            guard let current = try? Data(contentsOf: file) else { return nil }
            let directory = AppPaths.supportURL.appendingPathComponent("Signing Backups")
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
            )) ?? []
            let ordered = files.filter { $0.pathExtension == "json" }.map { url in
                (url: url, modified: (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast)
            }.sorted {
                if $0.modified == $1.modified { return $0.url.lastPathComponent > $1.url.lastPathComponent }
                return $0.modified > $1.modified
            }
            for item in ordered {
                if let data = try? Data(contentsOf: item.url),
                   let change = try? JSONDecoder().decode(SigningChange.self, from: data),
                   change.matches(target), change.after == current { return change }
            }
            return nil
        }.value
    }
}
