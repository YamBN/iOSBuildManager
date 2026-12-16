import Foundation
import Security

/// Pure helpers around `xcodebuild`: scheme discovery, argument construction,
/// locating the built `.app`, and reading its version metadata.
enum XcodeBuildService {
    static let xcodebuildPath = "/usr/bin/xcodebuild"

    /// Returns the list of schemes for a project/workspace via `xcodebuild -list`.
    static func schemes(for project: Project) async throws -> [String] {
        var args = ["-list"]
        args += project.isWorkspace ? ["-workspace", project.path] : ["-project", project.path]
        let lines = try await ShellRunner.collect(command: xcodebuildPath, arguments: args)
        return parseSchemes(lines: lines)
    }

    /// Parses the `Schemes:` section out of `xcodebuild -list` output.
    static func parseSchemes(lines: [String]) -> [String] {
        var inSchemes = false
        var schemes: [String] = []
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            if lower.hasPrefix("schemes:") {
                inSchemes = true
                continue
            }
            guard inSchemes else { continue }
            if line.isEmpty {
                if !schemes.isEmpty { break } else { continue }
            }
            // Stop if a new labelled section appears (e.g. "Targets:").
            if line.contains(":") && !line.contains("/") {
                if !schemes.isEmpty { break } else { continue }
            }
            schemes.append(line)
        }
        return schemes
    }

    /// Detects whether the project's selected scheme targets iOS or macOS by
    /// reading `SUPPORTED_PLATFORMS` from `xcodebuild -showBuildSettings`.
    static func detectPlatform(for project: Project) async -> ProjectPlatform {
        var args = ["-showBuildSettings"]
        args += project.isWorkspace ? ["-workspace", project.path] : ["-project", project.path]
        if let scheme = project.selectedScheme { args += ["-scheme", scheme] }
        guard let lines = try? await ShellRunner.collect(command: xcodebuildPath, arguments: args) else {
            return .unknown
        }
        return parsePlatform(fromBuildSettings: lines)
    }

    /// Parses `SUPPORTED_PLATFORMS` (falling back to `PLATFORM_NAME`/`SDKROOT`)
    /// out of `-showBuildSettings` output. iOS wins when a target supports both
    /// (e.g. Mac Catalyst) since this app's primary job is iOS sideloading.
    static func parsePlatform(fromBuildSettings lines: [String]) -> ProjectPlatform {
        func value(of key: String) -> String? {
            for raw in lines {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix(key),
                   let eq = line.firstIndex(of: "=") {
                    let lhs = line[..<eq].trimmingCharacters(in: .whitespaces)
                    guard lhs == key else { continue }
                    return line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces).lowercased()
                }
            }
            return nil
        }

        let haystack = [value(of: "SUPPORTED_PLATFORMS"), value(of: "PLATFORM_NAME"), value(of: "SDKROOT")]
            .compactMap { $0 }
            .joined(separator: " ")

        if haystack.contains("iphoneos") || haystack.contains("iphonesimulator") { return .iOS }
        if haystack.contains("macosx") { return .macOS }
        return .unknown
    }

    /// Builds the `xcodebuild` argument vector for a clean, controlled build.
    static func buildArguments(for project: Project) -> [String] {
        var args: [String] = []
        args += project.isWorkspace ? ["-workspace", project.path] : ["-project", project.path]
        if let scheme = project.selectedScheme { args += ["-scheme", scheme] }
        args += ["-configuration", project.configurationName]
        args += ["-destination", project.destination.xcodebuildDestination]
        args += ["-derivedDataPath", buildData(for: project).path]
        if let icon = project.appIconSourceOverride { args.append("ASSETCATALOG_COMPILER_APPICON_NAME=\(icon)") }
        if let version = project.marketingVersionOverride { args.append("MARKETING_VERSION=\(version)") }
        if let number = project.buildNumberOverride { args.append("CURRENT_PROJECT_VERSION=\(number)") }
        args += ["-allowProvisioningUpdates", "build"]
        return args
    }

    static func buildData(for project: Project) -> URL {
        let base = AppPaths.derivedData(for: project)
        guard let id = project.workflowID else { return base }
        return base.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// The build products subfolder, e.g. `Release-iphoneos` or `Debug-iphonesimulator`.
    static func productsSubfolder(for project: Project) -> String {
        let platform: String
        switch project.destination {
        case .genericIOSSimulator: platform = "iphonesimulator"
        case .genericIOS, .connectedDevice: platform = "iphoneos"
        case .macOS: return project.configurationName  // e.g. Build/Products/Release
        }
        return "\(project.configurationName)-\(platform)"
    }

    /// Locates the built `.app` inside the controlled DerivedData folder.
    static func locateApp(for project: Project) throws -> URL {
        let products = buildData(for: project)
            .appendingPathComponent("Build/Products", isDirectory: true)
        let dir = products.appendingPathComponent(productsSubfolder(for: project), isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else {
            throw BuildError.noAppInProducts(dir)
        }
        let contents = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let apps = contents.filter { $0.pathExtension == "app" }
        guard let firstApp = apps.first else {
            throw BuildError.noAppInProducts(dir)
        }
        // Prefer the app whose name matches the project name; otherwise the first.
        if let match = apps.first(where: { $0.deletingPathExtension().lastPathComponent == project.name }) {
            return match
        }
        return firstApp
    }

    struct SigningInformation: Equatable {
        let certificate: Data?
        let timestamped: Bool
        var teamID: String?
        var applicationIdentifier: String?
        var signingIdentifier: String?
        var entitlements: NSDictionary?
        var hardenedRuntime = false
    }

    static func signingInformation(at url: URL, strict: Bool = false) throws -> SigningInformation? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else {
            throw BuildError.generic("Could not inspect the application’s signing information.")
        }
        let validation = strict
            ? kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures
            : kSecCSBasicValidateOnly
        let flags = SecCSFlags.noNetworkAccess.union(SecCSFlags(rawValue: validation))
        let validity = SecStaticCodeCheckValidity(code, flags, nil)
        if validity == errSecCSUnsigned { return nil }
        guard validity == errSecSuccess else {
            throw BuildError.generic(strict ? "The app or its nested code failed strict signature verification."
                                     : "The original app signature could not be validated.")
        }
        var metadata: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &metadata) == errSecSuccess,
              let metadata = metadata as? [String: Any],
              let flags = metadata[kSecCodeInfoFlags as String] as? UInt32,
              let identifier = metadata[kSecCodeInfoIdentifier as String] as? String else {
            throw BuildError.generic("Could not read the application’s signing information.")
        }
        let signatureFlags = SecCodeSignatureFlags(rawValue: flags)
        let isAdHoc = signatureFlags.contains(.adhoc)
        let certificate = (metadata[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first
        guard isAdHoc || certificate != nil else {
            throw BuildError.generic("Could not identify the certificate that originally signed the application.")
        }
        let entitlements = metadata[kSecCodeInfoEntitlementsDict as String] as? NSDictionary
        return SigningInformation(certificate: isAdHoc ? nil : certificate.map { SecCertificateCopyData($0) as Data },
                                  timestamped: !isAdHoc && metadata[kSecCodeInfoTimestamp as String] != nil,
                                  teamID: (metadata[kSecCodeInfoTeamIdentifier as String] as? String)
                                      ?? (entitlements?["com.apple.developer.team-identifier"] as? String),
                                  applicationIdentifier: entitlements?["application-identifier"] as? String,
                                  signingIdentifier: identifier, entitlements: entitlements?.count == 0 ? nil : entitlements,
                                  hardenedRuntime: signatureFlags.contains(.runtime))
    }

    /// Returns the app's code-signing authority (e.g. "Apple Development: …"),
    /// "ad-hoc" for ad-hoc signatures, or nil when the bundle is unsigned.
    ///
    /// Unsigned IPAs are fine for SideStore/AltStore (they re-sign with the
    /// user's Apple ID) but cannot be installed directly via devicectl, so the
    /// build pipeline surfaces this as a warning rather than an error.
    static func codesignAuthority(at appURL: URL) async -> String? {
        guard let lines = try? await ShellRunner.collect(
            command: "/usr/bin/codesign",
            arguments: ["-dvv", appURL.path]
        ) else { return nil }

        if lines.contains(where: { $0.contains("code object is not signed") }) {
            return nil
        }
        if let authority = lines.first(where: { $0.hasPrefix("Authority=") }) {
            return String(authority.dropFirst("Authority=".count))
        }
        // Ad-hoc signatures have a Signature=adhoc line and no Authority lines.
        if lines.contains(where: { $0.contains("Signature=adhoc") }) {
            return "ad-hoc"
        }
        // Signed (CodeDirectory present) but authority unknown.
        if lines.contains(where: { $0.hasPrefix("CodeDirectory") }) {
            return "signed (unknown authority)"
        }
        return nil
    }

    /// Reads `CFBundleShortVersionString` and `CFBundleVersion` from a built
    /// app. iOS bundles keep Info.plist at the bundle root; macOS bundles keep
    /// it under `Contents/`, so both locations are tried.
    static func readAppInfo(at appURL: URL) throws -> (version: String, buildNumber: String) {
        let candidates = [
            appURL.appendingPathComponent("Info.plist"),
            appURL.appendingPathComponent("Contents/Info.plist"),
        ]
        guard let data = candidates.lazy.compactMap({ try? Data(contentsOf: $0) }).first,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else { throw BuildError.appInfoReadFailed }
        let version = (plist["CFBundleShortVersionString"] as? String) ?? "0.0.0"
        let build = (plist["CFBundleVersion"] as? String) ?? "0"
        return (version, build)
    }
}

struct ResolvedTarget: Identifiable, Hashable, Sendable {
    var target: String
    var settings: [String: String]
    var localizedName: LocalizedName?

    struct LocalizedName: Hashable, Sendable {
        let value: String
        let language: String
    }

    var preferredDisplayName: String { localizedName?.value ?? displayName }

    var id: String { [settings["PROJECT_FILE_PATH"] ?? "", target, configuration].joined(separator: "|") }
    var appearanceKey: String { [id, platform.rawValue].joined(separator: "|") }
    var configuration: String { settings["CONFIGURATION"] ?? "" }
    var bundleIdentifier: String { infoPlistValue("CFBundleIdentifier", setting: "PRODUCT_BUNDLE_IDENTIFIER") }
    var team: String { settings["DEVELOPMENT_TEAM"] ?? "" }
    var signingStyle: String { settings["CODE_SIGN_STYLE"] ?? "" }
    var identity: String { settings["CODE_SIGN_IDENTITY"] ?? "" }
    var profile: String { settings["PROVISIONING_PROFILE_SPECIFIER"].flatMap { $0.isEmpty ? nil : $0 } ?? settings["PROVISIONING_PROFILE"] ?? "" }
    var product: String { settings["FULL_PRODUCT_NAME"] ?? "" }
    var isApplication: Bool { product.hasSuffix(".app") }
    var isIOSSimulator: Bool { settings["PLATFORM_NAME"] == "iphonesimulator" }
    var platform: ProjectPlatform {
        XcodeBuildService.parsePlatform(fromBuildSettings: ["    PLATFORM_NAME = " + (settings["PLATFORM_NAME"] ?? "")])
    }

    var displayName: String {
        let plist = sourceInfo
        let productName = resolved(settings["PRODUCT_NAME"])
        return explicitDisplayName(in: plist)
            ?? (generatesInfoPlist ? productName : nil) ?? resolvedSource(plist["CFBundleName"])
            ?? productName ?? target
    }

    private func explicitDisplayName(in plist: [String: Any]) -> String? {
        let generated = generatesInfoPlist ? resolved(settings["INFOPLIST_KEY_CFBundleDisplayName"]) : nil
        return generated ?? resolvedSource(plist["CFBundleDisplayName"])
    }

    func localizedDisplayName(preferences: [String]) -> LocalizedName? {
        guard isApplication, let source = resolved(settings["SRCROOT"]), source.hasPrefix("/"),
              let resources = XcodeBuildService.TargetResources(target: self,
                  sourceRoot: URL(fileURLWithPath: source, isDirectory: true)),
              let tables = resources.localizedInfoPlists(), !tables.isEmpty else { return nil }

        let development = resolved(settings["DEVELOPMENT_LANGUAGE"]) ?? resources.developmentRegion
        let languages = Set(tables.keys).union(development.map { [$0] } ?? [])
        let preferred = Bundle.preferredLocalizations(from: languages.sorted(),
            forPreferences: preferences + (development.map { [$0] } ?? []))
        let hasDisplayName = explicitDisplayName(in: sourceInfo) != nil
        for language in preferred {
            guard let table = tables[language] else { continue }
            let name = resolved(table["CFBundleDisplayName"], expand: false)
                ?? (hasDisplayName ? nil : resolved(table["CFBundleName"], expand: false))
            if let name { return LocalizedName(value: name, language: language) }
        }
        return nil
    }

    var marketingVersion: String { infoPlistValue("CFBundleShortVersionString", setting: "MARKETING_VERSION") }
    var buildNumber: String { infoPlistValue("CFBundleVersion", setting: "CURRENT_PROJECT_VERSION") }
    var iconName: String {
        if let asset = resolved(settings["ASSETCATALOG_COMPILER_APPICON_NAME"]) { return asset }
        let plist = sourceInfo
        let icons = plist["CFBundleIcons"] as? [String: Any]
        let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
        if let name = resolvedSource(primary?["CFBundleIconName"]) ?? resolvedSource(plist["CFBundleIconName"]) {
            return name
        }
        guard let file = resolvedSource(plist["CFBundleIconFile"]) else { return "" }
        return (file as NSString).pathExtension.lowercased() == "icns" ? (file as NSString).deletingPathExtension : file
    }

    var builtAppURL: URL? {
        guard isApplication, let directory = settings["TARGET_BUILD_DIR"] else { return nil }
        return URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(product)
    }

    private var sourceInfo: [String: Any] {
        guard let path = resolved(settings["INFOPLIST_FILE"]) else { return [:] }
        let url: URL
        if path.hasPrefix("/") {
            url = URL(fileURLWithPath: path)
        } else {
            guard let root = resolved(settings["SRCROOT"]), root.hasPrefix("/") else { return [:] }
            url = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(path)
        }
        return BuildBrandingService.readPlist(at: url) ?? [:]
    }

    private var generatesInfoPlist: Bool { settings["GENERATE_INFOPLIST_FILE"]?.uppercased() == "YES" }

    private func infoPlistValue(_ key: String, setting: String) -> String {
        let configured = resolved(settings[setting])
        return (generatesInfoPlist ? configured : nil) ?? resolvedSource(sourceInfo[key]) ?? configured ?? ""
    }

    private func resolvedSource(_ value: Any?) -> String? {
        resolved(value as? String, expand: settings["INFOPLIST_EXPAND_BUILD_SETTINGS"]?.uppercased() != "NO")
    }

    private static let buildSettingReference = try? NSRegularExpression(pattern: #"\$\(([A-Za-z0-9_]+)\)|\$\{([A-Za-z0-9_]+)\}"#)

    private func resolved(_ text: String?, expand: Bool = true) -> String? {
        guard var value = text, !value.isEmpty else { return nil }
        if expand, let references = Self.buildSettingReference {
            // Xcode normally resolves settings itself. Bound references from
            // source plists so a cyclic or unsupported expression stays unknown.
            for _ in 0..<12 where value.contains("$(") || value.contains("${") {
                let matches = references.matches(in: value, range: NSRange(value.startIndex..., in: value))
                guard !matches.isEmpty else { break }
                let next = NSMutableString(string: value)
                for match in matches.reversed() {
                    let capture = match.range(at: 1).location == NSNotFound ? 2 : 1
                    guard let key = Range(match.range(at: capture), in: value),
                          let replacement = settings[String(value[key])] else { continue }
                    next.replaceCharacters(in: match.range, with: replacement)
                }
                let updated = next as String
                guard updated != value, updated.utf8.count <= 65_536 else { break }
                value = updated
            }
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.contains("$(") || trimmed.contains("${") ? nil : trimmed
    }
}

extension XcodeBuildService {
    static func iconSourceOverride(for target: ResolvedTarget?, applicationCount: Int, project: Project) throws -> String? {
        let source = target == nil ? project.appIconSourceOverride : target.flatMap { project.appIconSource(for: $0) }
        guard let source else { return nil }
        guard applicationCount == 1, target != nil else {
            // Xcode applies a command-line setting to the entire scheme.
            throw BuildError.generic("Choose a scheme that builds only this app to use the icon override. You can also edit the target’s configured app icon in Xcode.")
        }
        return source
    }

    static func resolvedTargets(for project: Project, includeLocalizedNames: Bool = false) async throws -> [ResolvedTarget] {
        guard !project.isSwiftPackage, project.selectedScheme != nil else { return [] }
        var args = Array(buildArguments(for: project).dropLast(2))
        args += ["-showBuildSettings", "-json"]
        var lines: [String] = []
        for try await line in ShellRunner.stream(command: xcodebuildPath, arguments: args, cwd: project.workingDirectory, includeStandardError: false) {
            lines.append(line)
        }
        let targets = try parseResolvedTargets(lines.joined(separator: "\n"))
        guard includeLocalizedNames else { return targets }
        let scan = Task.detached(priority: .utility) {
            let preferences = Locale.preferredLanguages
            return targets.map { target in
                guard !Task.isCancelled else { return target }
                var target = target
                target.localizedName = target.localizedDisplayName(preferences: preferences)
                return target
            }
        }
        return await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
    }

    static func parseResolvedTargets(_ output: String) throws -> [ResolvedTarget] {
        struct Entry: Decodable {
            var target: String
            var buildSettings: [String: String]
        }
        let decoder = JSONDecoder()
        let data = Data(output.utf8)
        let entries: [Entry]
        if let decoded = try? decoder.decode([Entry].self, from: data) {
            entries = decoded
        } else {
            // Package resolution may write a preamble to stdout. Ignore
            // inline brackets and start at the JSON array's own line.
            let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
            guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[" }),
                  let end = lines.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "]" }),
                  start <= end else {
                throw BuildError.generic("Xcode did not return resolved build settings.")
            }
            entries = try decoder.decode([Entry].self, from: Data(lines[start...end].joined(separator: "\n").utf8))
        }
        return entries.map { ResolvedTarget(target: $0.target, settings: $0.buildSettings) }
    }
}

extension XcodeBuildService {
    struct ProjectItems: Decodable, Sendable {
        var schemes: [String]?
        var targets: [String]?
        var configurations: [String]?
    }

    static func projectItems(for project: Project) async throws -> ProjectItems {
        if project.isSwiftPackage {
            return ProjectItems(schemes: try await SwiftPackageService.executableProducts(atPackageDir: project.workingDirectory),
                                targets: nil, configurations: BuildConfiguration.allCases.map(\.rawValue))
        }
        let container = project.isWorkspace ? "-workspace" : "-project"
        var lines: [String] = []
        for try await line in ShellRunner.stream(command: xcodebuildPath,
            arguments: [container, project.path, "-list", "-json"], cwd: project.workingDirectory,
            includeStandardError: false) { lines.append(line) }
        let data = lines.joined(separator: "\n")
        guard let start = data.range(of: "\n{")?.upperBound ?? (data.hasPrefix("{") ? data.index(after: data.startIndex) : nil),
              let end = data.lastIndex(of: "}") else {
            throw BuildError.generic("Xcode did not return project metadata.")
        }
        let json = Data(data[data.index(before: start)...end].utf8)
        let result = try JSONDecoder().decode([String: ProjectItems].self, from: json)
        guard let items = result["project"] ?? result["workspace"] else {
            throw BuildError.generic("Xcode did not list a project or workspace.")
        }
        return items
    }

    /// A workspace's scheme listing omits its member configurations. Read
    /// names from the native targets Xcode reported for the resolved scheme.
    static func memberConfigurations(for targets: [ResolvedTarget]) async -> [String] {
        await Task.detached(priority: .utility) {
            let byProject = Dictionary(grouping: targets) { $0.settings["PROJECT_FILE_PATH"] ?? "" }
            var configurations = Set(targets.map(\.configuration).filter { !$0.isEmpty })
            for (path, members) in byProject where path.hasPrefix("/") && path.hasSuffix(".xcodeproj") {
                let file = URL(fileURLWithPath: path).appendingPathComponent("project.pbxproj")
                guard let data = try? Data(contentsOf: file),
                      let project = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
                      let objects = project["objects"] as? [String: [String: Any]] else { continue }
                let names = Set(members.map(\.target))
                for target in objects.values where target["isa"] as? String == "PBXNativeTarget" {
                    guard let name = target["name"] as? String, names.contains(name),
                          let list = target["buildConfigurationList"] as? String,
                          let ids = objects[list]?["buildConfigurations"] as? [String] else { continue }
                    configurations.formUnion(ids.compactMap { objects[$0]?["name"] as? String })
                }
            }
            return configurations.sorted()
        }.value
    }
}

extension XcodeBuildService {
    /// Resources declared in one Xcode target's Resources phase or buildable folders.
    struct TargetResources {
        let objects: [String: [String: Any]]
        let references: [String]
        let developmentRegion: String?
        private let unfilteredReferences: Set<String>
        private let sourceRoot: URL
        private let synchronizedGroups: [String]
        private let targetID: String
        private let targetPhases: Set<String>
        private let groupChildren: [String: [String]]

        init?(target: ResolvedTarget, sourceRoot: URL) {
            guard let project = target.settings["PROJECT_FILE_PATH"],
                  let data = try? Data(contentsOf: URL(fileURLWithPath: project).appendingPathComponent("project.pbxproj")),
                  let file = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
                  let objects = file["objects"] as? [String: [String: Any]] else { return nil }
            let nativeTargets = objects.filter { _, object in
                object["isa"] as? String == "PBXNativeTarget" && object["name"] as? String == target.target
            }
            guard nativeTargets.count == 1, let (targetID, native) = nativeTargets.first,
                  let phases = native["buildPhases"] as? [String] else { return nil }
            self.targetID = targetID
            self.targetPhases = Set(phases)
            self.synchronizedGroups = native["fileSystemSynchronizedGroups"] as? [String] ?? []
            self.groupChildren = objects.compactMapValues { object -> [String]? in
                guard let type = object["isa"] as? String, ["PBXGroup", "PBXVariantGroup"].contains(type) else { return nil }
                return object["children"] as? [String]
            }
            self.objects = objects
            self.sourceRoot = sourceRoot
            let resourceFiles = phases.compactMap { objects[$0] }
                .filter { $0["isa"] as? String == "PBXResourcesBuildPhase" }
                .flatMap { $0["files"] as? [String] ?? [] }
                .compactMap { objects[$0] }
            self.references = resourceFiles.compactMap { $0["fileRef"] as? String }
            self.unfilteredReferences = Set(resourceFiles.compactMap { file in
                guard file["platformFilter"] == nil, file["platformFilters"] == nil else { return nil }
                return file["fileRef"] as? String
            })
            let root = (file["rootObject"] as? String).flatMap { objects[$0] }
            self.developmentRegion = root?["developmentRegion"] as? String
        }

        func localizedInfoPlists() -> [String: [String: String]]? {
            let names: Set<String> = ["InfoPlist.xcstrings", "InfoPlist.strings"]
            guard let synchronized = synchronizedResourceURLs(matching: { names.contains($0.lastPathComponent) }) else { return nil }
            var files = Set(synchronized)
            for reference in Set(references) {
                let object = objects[reference]
                let path = object?["path"] as? String ?? object?["name"] as? String ?? ""
                guard names.contains((path as NSString).lastPathComponent) else { continue }
                guard unfilteredReferences.contains(reference) else { return nil }
                for variant in object?["children"] as? [String] ?? [reference] {
                    guard let url = resolvedURL(variant), names.contains(url.lastPathComponent) else { return nil }
                    files.insert(url.standardizedFileURL)
                }
            }

            var tables: [String: [String: String]] = [:]
            for url in files {
                if url.pathExtension == "xcstrings" {
                    guard let catalog = Self.localizedCatalog(at: url) else { return nil }
                    for (language, table) in catalog {
                        guard tables.updateValue(table, forKey: language) == nil else { return nil }
                    }
                } else {
                    let locale = url.deletingLastPathComponent()
                    guard locale.pathExtension == "lproj" else { continue }
                    guard let table = BuildBrandingService.readPlist(at: url) as? [String: String] else { return nil }
                    let language = locale.deletingPathExtension().lastPathComponent
                    guard tables.updateValue(table, forKey: language) == nil else { return nil }
                }
            }
            return tables
        }

        func synchronizedResourceURLs(matching matches: (URL) -> Bool) -> [URL]? {
            var result: [URL] = []
            let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .isPackageKey]
            let fm = FileManager.default
            for id in synchronizedGroups {
                guard let group = objects[id], group["isa"] as? String == "PBXFileSystemSynchronizedRootGroup",
                      let root = resolvedURL(id)?.standardizedFileURL,
                      let rootValues = try? root.resourceValues(forKeys: keys),
                      rootValues.isDirectory == true, rootValues.isSymbolicLink == false else { return nil }
                var excluded = Set((group["explicitFolders"] as? [String] ?? []).map(Self.normalizedPath))
                var conditional = (group["explicitFileTypes"] as? [String: String] ?? [:]).keys.map(Self.normalizedPath)
                for exceptionID in group["exceptions"] as? [String] ?? [] {
                    guard let exception = objects[exceptionID] else { return nil }
                    switch exception["isa"] as? String {
                    case "PBXFileSystemSynchronizedBuildFileExceptionSet":
                        guard exception["target"] as? String == targetID else { continue }
                        excluded.formUnion((exception["membershipExceptions"] as? [String] ?? []).map(Self.normalizedPath))
                        conditional += (exception["platformFiltersByRelativePath"] as? [String: Any] ?? [:]).keys.map(Self.normalizedPath)
                    case "PBXFileSystemSynchronizedGroupBuildPhaseMembershipExceptionSet":
                        if let phase = exception["buildPhase"] as? String, targetPhases.contains(phase) { return nil }
                    default:
                        return nil
                    }
                }

                var inaccessible = false
                guard let entries = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                    options: [.skipsHiddenFiles], errorHandler: { _, _ in inaccessible = true; return false }) else { return nil }
                for case let url as URL in entries {
                    guard !Task.isCancelled else { return nil }
                    // Foundation can spell the root and entries differently, for example /tmp and /private/tmp.
                    let relative = Self.normalizedPath(url.pathComponents.suffix(entries.level).joined(separator: "/"))
                    guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
                    if values.isSymbolicLink == true || excluded.contains(relative) {
                        if values.isDirectory == true { entries.skipDescendants() }
                        continue
                    }
                    if matches(url), values.isDirectory == true || values.isRegularFile == true {
                        if conditional.contains(where: { relative == $0 || relative.hasPrefix($0 + "/") }) { return nil }
                        result.append(url.standardizedFileURL)
                        if values.isDirectory == true { entries.skipDescendants() }
                    } else if values.isPackage == true && url.pathExtension != "lproj" {
                        entries.skipDescendants()
                    }
                }
                guard !inaccessible else { return nil }
            }
            return result
        }

        private static func normalizedPath(_ path: String) -> String {
            path.split(separator: "/").filter { $0 != "." }.joined(separator: "/").precomposedStringWithCanonicalMapping
        }

        private static func localizedCatalog(at url: URL) -> [String: [String: String]]? {
            struct Catalog: Decodable {
                struct Entry: Decodable {
                    struct Localization: Decodable {
                        struct Unit: Decodable {
                            let value: String
                        }
                        let stringUnit: Unit?
                    }
                    let localizations: [String: Localization]?
                    let shouldTranslate: Bool?
                }
                let strings: [String: Entry]
            }
            guard let data = try? Data(contentsOf: url), let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else {
                return nil
            }
            var tables: [String: [String: String]] = [:]
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                guard let entry = catalog.strings[key], entry.shouldTranslate != false else { continue }
                for (language, localization) in entry.localizations ?? [:] {
                    if let value = localization.stringUnit?.value { tables[language, default: [:]][key] = value }
                }
            }
            return tables
        }

        func resolvedURL(_ id: String, visited: Set<String> = []) -> URL? {
            guard !visited.contains(id), let object = objects[id] else { return nil }
            let path = object["path"] as? String ?? ""
            guard !path.contains("$("), !path.contains("${") else { return nil }
            switch object["sourceTree"] as? String {
            case "<absolute>": return path.hasPrefix("/") ? URL(fileURLWithPath: path) : nil
            case "SOURCE_ROOT", "PROJECT_DIR":
                return path.isEmpty ? sourceRoot : sourceRoot.appendingPathComponent(path)
            case "<group>":
                let parents = groupChildren.keys.filter { groupChildren[$0]?.contains(id) == true }
                if parents.isEmpty { return path.isEmpty ? sourceRoot : sourceRoot.appendingPathComponent(path) }
                guard parents.count == 1, let parentID = parents.first,
                      let parent = resolvedURL(parentID, visited: visited.union([id])) else { return nil }
                return path.isEmpty ? parent : parent.appendingPathComponent(path)
            default: return nil
            }
        }
    }
}
