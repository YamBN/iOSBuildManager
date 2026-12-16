import AppKit
import Foundation

enum IconAppearance: String, CaseIterable, Identifiable, Sendable {
    case standard, dark, tinted, clear
    var id: Self { self }
    var title: String {
        switch self {
        case .standard: "Default / Light"
        case .dark: "Dark"
        case .tinted: "Tinted"
        case .clear: "Clear / Liquid Glass"
        }
    }

    var luminosity: String? {
        switch self {
        case .standard, .clear: nil
        case .dark, .tinted: rawValue
        }
    }
}

enum AppIconCatalog {
    struct Toolchain: Sendable {
        var majorVersion = 0
        var iconComposer: URL?
    }

    struct Resource: Identifiable, Hashable, Sendable {
        let url: URL
        var id: URL { url }
        var name: String { url.deletingPathExtension().lastPathComponent }
        var composer: Bool { url.pathExtension == "icon" }
    }

    struct Discovery: Sendable {
        var resources: [Resource] = []
        var verifiedMembership = false
    }

    struct Change: Codable {
        var catalog: URL
        var original: Data
        var edited: Data
        var images: [GeneratedImage]?
        // Earlier backups recorded one file at the top level.
        var image: URL?
        var imageData: Data?

        var generatedImages: [GeneratedImage] {
            if let images { return images }
            if let image, let imageData { return [.init(url: image, data: imageData)] }
            return []
        }
    }

    struct GeneratedImage: Codable {
        var url: URL
        var data: Data
    }

    struct PendingEdit: Codable {
        let before: Data
        let previous: Change?
        let next: Change
    }

    static func activeToolchain() async throws -> Toolchain {
        let selection = try await ShellRunner.collect(command: "/usr/bin/xcode-select", arguments: ["--print-path"])
        let developer = selection.first(where: { $0.hasPrefix("/") })
        let environment = developer.map { ["DEVELOPER_DIR": $0] }
        var version = 0
        for try await line in ShellRunner.stream(command: XcodeBuildService.xcodebuildPath, arguments: ["-version"],
                                                 throwOnNonZero: false, environment: environment) {
            if line.hasPrefix("Xcode ") {
                version = Int(line.dropFirst("Xcode ".count).split(separator: ".").first ?? "") ?? 0
            }
        }
        let composer = developer.flatMap {
            composerApplication(in: URL(fileURLWithPath: $0, isDirectory: true), xcode: version)
        }
        return Toolchain(majorVersion: version, iconComposer: composer)
    }

    static func composerApplication(in developer: URL, xcode: Int) -> URL? {
        guard xcode >= 26, developer.isFileURL else { return nil }
        let app = developer.deletingLastPathComponent()
            .appendingPathComponent("Applications/Icon Composer.app", isDirectory: true)
        guard let bundle = Bundle(url: app), bundle.bundleIdentifier == "com.apple.IconComposer",
              let executable = bundle.executableURL, FileManager.default.isExecutableFile(atPath: executable.path) else {
            return nil
        }
        return app
    }

    static func supportsComposerBuilds(platform: ProjectPlatform, xcode: Int) -> Bool {
        xcode >= 26 && (platform == .iOS || platform == .macOS)
    }

    static func resources(for target: ResolvedTarget) async -> Discovery {
        guard let source = target.settings["SRCROOT"], source.hasPrefix("/") else { return Discovery() }
        let root = URL(fileURLWithPath: source, isDirectory: true)
        return await Task.detached(priority: .utility) {
            guard let containers = explicitIconContainers(for: target, sourceRoot: root) else {
                return Discovery(resources: findResources(in: root))
            }
            let resources = containers.flatMap { url in
                url.pathExtension == "icon" ? [Resource(url: url)] : findResources(in: url)
            }
            return Discovery(resources: Array(Set(resources)).sorted { $0.url.path < $1.url.path }, verifiedMembership: true)
        }.value
    }

    private static func explicitIconContainers(for target: ResolvedTarget, sourceRoot: URL) -> [URL]? {
        let extensions: Set<String> = ["xcassets", "icon"]
        guard let resources = XcodeBuildService.TargetResources(target: target, sourceRoot: sourceRoot),
              let synchronized = resources.synchronizedResourceURLs(matching: { extensions.contains($0.pathExtension) })
        else { return nil }
        var containers = synchronized
        for reference in resources.references {
            guard let path = resources.objects[reference]?["path"] as? String,
                  extensions.contains((path as NSString).pathExtension) else { continue }
            guard let url = resources.resolvedURL(reference), FileManager.default.fileExists(atPath: url.path) else { return nil }
            containers.append(url.standardizedFileURL)
        }
        return containers
    }

    private static func findResources(in root: URL) -> [Resource] {
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey]
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]) else { return [] as [Resource] }
        var result: [Resource] = []
        let excluded: Set<String> = ["Build", "DerivedData", "Pods", "Carthage", "node_modules", "SourcePackages", "vendor"]
        for case let url as URL in files {
            if (try? url.resourceValues(forKeys: Set(keys)).isSymbolicLink) == true { continue }
            if excluded.contains(url.lastPathComponent) {
                files.skipDescendants()
                continue
            }
            if ["appiconset", "icon"].contains(url.pathExtension) {
                result.append(.init(url: url))
                files.skipDescendants()
            } else if ["xcodeproj", "xcworkspace", "app", "xcarchive", "framework"].contains(url.pathExtension) {
                files.skipDescendants()
            }
        }
        return result.sorted { $0.url.path < $1.url.path }
    }


    static func supported(_ appearance: IconAppearance, for resource: Resource,
                          platform: ProjectPlatform, xcode: Int) -> Bool {
        if resource.composer { return supportsComposerBuilds(platform: platform, xcode: xcode) }
        if appearance == .standard { return platform == .iOS || platform == .macOS }
        return (appearance == .dark || appearance == .tinted) && platform == .iOS && xcode >= 16
    }

    static func preview(_ appearance: IconAppearance, in resource: Resource, platform: ProjectPlatform) -> URL? {
        guard appearance != .clear, !resource.composer,
              let data = try? Data(contentsOf: resource.url.appendingPathComponent("Contents.json")),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = root["images"] as? [[String: Any]] else { return nil }
        return entries.compactMap { row -> (size: Int, url: URL)? in
            guard let size = pixelSize(row, appearance: appearance, platform: platform),
                  let file = row["filename"] as? String, !file.isEmpty,
                  URL(fileURLWithPath: file).lastPathComponent == file else { return nil }
            return (size, resource.url.appendingPathComponent(file))
        }.max { $0.size < $1.size }?.url
    }

    static func edit(_ appearance: IconAppearance, in resource: Resource, image: URL, backup: URL, platform: ProjectPlatform) throws {
        guard !resource.composer, appearance != .clear,
              let source = try? Data(contentsOf: image), let input = NSBitmapImageRep(data: source), input.pixelsWide == 1024, input.pixelsHigh == 1024,
              let data = input.representation(using: .png, properties: [:]), let cgImage = input.cgImage else {
            throw BuildError.generic("Select a readable 1024 × 1024 image for the app icon.")
        }
        try finishPendingEdit(backup)
        let manifest = resource.url.appendingPathComponent("Contents.json")
        let previous = try Data(contentsOf: manifest)
        let prior = loadBackup(backup)
        let baseline: Data
        if let prior {
            guard prior.catalog.standardizedFileURL == manifest.standardizedFileURL else {
                throw BuildError.generic("The saved edit belongs to a different icon catalog.")
            }
            _ = try matchingGeneratedImages(prior, requireAll: true)
            baseline = try restoredManifest(previous, for: prior)
            guard baseline != previous else {
                throw BuildError.generic("The previous icon edit is no longer active. Reset its backup before choosing another image.")
            }
        } else {
            guard !hasEdit(backup) else { throw BuildError.generic("The saved icon edit could not be read.") }
            baseline = previous
        }

        let prefix = "Buildlume-" + UUID().uuidString
        var sizes: Set<Int> = []
        let updated = try updatedManifest(baseline, appearance: appearance, platform: platform) { size in
            sizes.insert(size)
            return "\(prefix)-\(size).png"
        }
        let sourceImage = NSImage(cgImage: cgImage, size: NSSize(width: 1024, height: 1024))
        let generated = try sizes.sorted().map { size -> GeneratedImage in
            guard let png = size == 1024 ? data : BrandingStore.pngData(from: sourceImage, pixelSize: size) else {
                throw BuildError.generic("Could not render the app icon at \(size) pixels.")
            }
            return .init(url: resource.url.appendingPathComponent("\(prefix)-\(size).png"), data: png)
        }
        let next = Change(catalog: manifest, original: baseline, edited: updated, images: generated)
        let pending = PendingEdit(before: previous, previous: prior, next: next)
        let fm = FileManager.default
        let parent = backup.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let journal = pendingEditURL(backup)
        let temporary = parent.appendingPathComponent(".icon-edit-" + UUID().uuidString)
        defer { try? fm.removeItem(at: temporary) }
        try JSONEncoder().encode(pending).write(to: temporary, options: .atomic)
        try fm.linkItem(at: temporary, to: journal)
        do {
            for file in generated { try file.data.write(to: file.url, options: .withoutOverwriting) }
            guard try Data(contentsOf: manifest) == previous else {
                throw BuildError.generic("The asset changed while editing. Buildlume kept the recovery backup.")
            }
            try updated.write(to: manifest, options: .atomic)
        } catch {
            try? finishPendingEdit(backup)
            throw error
        }
        try finishPendingEdit(backup)
    }

    static func pendingEditURL(_ backup: URL) -> URL { backup.appendingPathExtension("pending") }

    static func hasEdit(_ backup: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: backup.path) || fm.fileExists(atPath: pendingEditURL(backup).path)
    }

    private static func finishPendingEdit(_ backup: URL) throws {
        let journal = pendingEditURL(backup)
        let fm = FileManager.default
        guard fm.fileExists(atPath: journal.path) else { return }
        let pending = try JSONDecoder().decode(PendingEdit.self, from: Data(contentsOf: journal))
        let manifest = try Data(contentsOf: pending.next.catalog)
        let discarded: Change?
        if manifest == pending.next.edited {
            _ = try matchingGeneratedImages(pending.next, requireAll: true)
            try JSONEncoder().encode(pending.next).write(to: backup, options: .atomic)
            discarded = pending.previous
        } else if manifest == pending.before {
            discarded = pending.next
        } else {
            throw BuildError.generic("The catalog changed during an unfinished icon edit. Review the recovery backup before editing.")
        }
        if let discarded {
            for file in try matchingGeneratedImages(discarded) { try fm.removeItem(at: file.url) }
        }
        try fm.removeItem(at: journal)
    }

    static func updatedManifest(_ data: Data, appearance: IconAppearance, platform: ProjectPlatform = .iOS,
                                filename: (Int) -> String) throws -> Data {
        guard appearance != .clear,
              var root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              var entries = root["images"] as? [[String: Any]],
              entries.contains(where: { pixelSize($0, appearance: .standard, platform: platform) != nil }) else {
            throw BuildError.generic("This catalog has no supported standard icon slots for the selected platform.")
        }
        if platform == .iOS && appearance != .standard {
            // Xcode 27 expects the platform on modern universal appearance slots.
            for index in entries.indices where entries[index]["idiom"] as? String == "universal"
                && entries[index]["size"] as? String == "1024x1024" && entries[index]["platform"] == nil {
                entries[index]["platform"] = "ios"
            }
        }
        let matching = entries.indices.compactMap { index in
            pixelSize(entries[index], appearance: appearance, platform: platform).map { (index, $0) }
        }
        let addsIOSVariant = platform == .iOS && appearance.luminosity != nil
        guard !matching.isEmpty || addsIOSVariant else {
            throw BuildError.generic("This catalog has no supported slots for the selected appearance.")
        }
        guard platform == .macOS || matching.count <= 1 else {
            throw BuildError.generic("More than one Xcode icon slot matches this appearance.")
        }
        for (index, size) in matching {
            entries[index]["filename"] = filename(size)
            if platform == .iOS { entries[index]["platform"] = "ios" }
        }
        if matching.isEmpty, let luminosity = appearance.luminosity {
            entries.append(["idiom": "universal", "platform": "ios", "size": "1024x1024",
                            "filename": filename(1024), "appearances": [["appearance": "luminosity", "value": luminosity]]])
        }
        root["images"] = entries
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    static func reset(_ backup: URL) throws {
        let recovering = FileManager.default.fileExists(atPath: pendingEditURL(backup).path)
        try finishPendingEdit(backup)
        guard let change = loadBackup(backup) else {
            if recovering && !hasEdit(backup) { return }
            throw BuildError.generic("No saved icon edit was found.")
        }
        let manifest = try Data(contentsOf: change.catalog)
        let restored = try restoredManifest(manifest, for: change)
        let existing = try matchingGeneratedImages(change)
        guard try Data(contentsOf: change.catalog) == manifest else {
            throw BuildError.generic("The asset changed while resetting.")
        }
        if manifest != restored { try restored.write(to: change.catalog, options: .atomic) }
        for file in existing { try FileManager.default.removeItem(at: file.url) }
        try FileManager.default.removeItem(at: backup)
    }

    private static func matchingGeneratedImages(_ change: Change, requireAll: Bool = false) throws -> [GeneratedImage] {
        let files = change.generatedImages
        let parent = change.catalog.deletingLastPathComponent().standardizedFileURL
        guard !files.isEmpty, files.allSatisfy({ $0.url.deletingLastPathComponent().standardizedFileURL == parent }) else {
            throw BuildError.generic("The saved icon edit is incomplete.")
        }
        let existing = files.filter { FileManager.default.fileExists(atPath: $0.url.path) }
        guard !requireAll || existing.count == files.count else {
            throw BuildError.generic("A generated icon image is missing. Reset the edit before choosing another image.")
        }
        guard try existing.allSatisfy({ file in
            let values = try file.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false else { return false }
            return try Data(contentsOf: file.url) == file.data
        }) else {
            throw BuildError.generic("A generated icon image has changed. Review it in Xcode before changing this appearance.")
        }
        return existing
    }

    private static func restoredManifest(_ manifest: Data, for change: Change) throws -> Data {
        if manifest == change.original || manifest == change.edited { return change.original }
        let conflict = BuildError.generic("An icon slot from this edit has changed. Review it in Xcode before resetting.")
        guard let original = try JSONSerialization.jsonObject(with: change.original) as? [String: Any],
              let before = original["images"] as? [[String: Any]],
              let edited = try JSONSerialization.jsonObject(with: change.edited) as? [String: Any],
              let after = edited["images"] as? [[String: Any]],
              var current = try JSONSerialization.jsonObject(with: manifest) as? [String: Any],
              var rows = current["images"] as? [[String: Any]] else { throw conflict }

        let generatedNames = Set(change.generatedImages.map { $0.url.lastPathComponent })
        let owned = after.indices.filter { index in
            (after[index]["filename"] as? String).map(generatedNames.contains) ?? false
        }
        guard !owned.isEmpty else { throw conflict }

        var changedRows = false
        for index in owned {
            let changed = after[index]
            let previous = before.indices.contains(index) ? before[index] : nil
            let slot = slotIdentity(changed)
            let matches = rows.indices.filter { slotIdentity(rows[$0]) == slot }
            if let previous {
                guard slotIdentity(previous) == slot, matches.count == 1, let row = matches.first else { throw conflict }
                if sameRestoredRow(rows[row], as: previous, normalizedBy: changed) { continue }
                guard NSDictionary(dictionary: rows[row]).isEqual(to: changed) else { throw conflict }
                // Keep Xcode’s normalized SDK annotation in a selective reset.
                var originalRow = previous
                if originalRow["platform"] == nil { originalRow["platform"] = rows[row]["platform"] }
                rows[row] = originalRow
                changedRows = true
            } else if !matches.isEmpty {
                guard matches.count == 1, let row = matches.first,
                      NSDictionary(dictionary: rows[row]).isEqual(to: changed) else { throw conflict }
                rows.remove(at: row)
                changedRows = true
            }
        }

        guard !rows.contains(where: { row in (row["filename"] as? String).map(generatedNames.contains) ?? false }) else {
            throw conflict
        }
        guard changedRows else { return manifest }
        current["images"] = rows
        return try JSONSerialization.data(withJSONObject: current, options: [.prettyPrinted, .sortedKeys])
    }

    private static func slotIdentity(_ row: [String: Any]) -> NSDictionary {
        let keys = Set(["idiom", "size", "scale", "platform", "appearances", "display-gamut", "role", "subtype"])
        var slot = row.filter { keys.contains($0.key) }
        if slot["platform"] as? String == "ios", slot["idiom"] as? String == "universal" {
            slot["platform"] = nil
        }
        return NSDictionary(dictionary: slot)
    }

    private static func sameRestoredRow(_ current: [String: Any], as original: [String: Any], normalizedBy edited: [String: Any]) -> Bool {
        var normalized = original
        if normalized["platform"] == nil { normalized["platform"] = edited["platform"] }
        let row = NSDictionary(dictionary: current)
        return row.isEqual(to: original) || row.isEqual(to: normalized)
    }

    static func loadBackup(_ url: URL) -> Change? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Change.self, from: data)
    }

    private static func pixelSize(_ row: [String: Any], appearance: IconAppearance, platform: ProjectPlatform) -> Int? {
        guard appearance != .clear else { return nil }
        let idiom = row["idiom"] as? String
        let size = row["size"] as? String
        let platformValue = row["platform"] as? String
        let isUniversal = idiom == "universal" && size == "1024x1024"
        let pixels: Int
        switch platform {
        case .iOS:
            guard isUniversal, platformValue == nil || platformValue == "ios" else { return nil }
            pixels = 1024
        case .macOS:
            guard appearance == .standard else { return nil }
            if isUniversal, platformValue == "macos" {
                pixels = 1024
            } else {
                guard idiom == "mac", platformValue == nil || platformValue == "macos",
                      let points = [16, 32, 128, 256, 512].first(where: { "\($0)x\($0)" == size }),
                      let scale = row["scale"] as? String, scale == "1x" || scale == "2x" else { return nil }
                pixels = points * (scale == "2x" ? 2 : 1)
            }
        case .unknown: return nil
        }
        let values = row["appearances"] as? [[String: String]] ?? []
        if let luminosity = appearance.luminosity {
            return values == [["appearance": "luminosity", "value": luminosity]] ? pixels : nil
        }
        return values.isEmpty ? pixels : nil
    }
}
