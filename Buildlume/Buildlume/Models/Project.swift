import Foundation

/// What kind of buildable thing a project points at. Xcode projects and
/// workspaces build with `xcodebuild`; Swift packages build with `swift build`.
enum ProjectKind: String, Codable, Sendable, Hashable {
    case xcodeproj
    case xcworkspace
    case swiftPackage
}

enum TargetDisplayName: Codable, Hashable, Sendable {
    case custom(String)
    case original
}

enum TargetBundleIcon: String, Codable, Hashable, Sendable {
    case custom
    case original
}

/// A saved Xcode project or Swift package that the user can build repeatedly.
///
/// The path is stored as an absolute filesystem path. Because the app is not
/// sandboxed (it must shell out to `xcodebuild`/`swift`), we do not need
/// security-scoped bookmarks.
struct Project: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String
    var path: String
    var isWorkspace: Bool
    /// Nil for projects saved by older versions (derived from `isWorkspace`).
    var kindRaw: String?
    var selectedScheme: String?
    var selectedTargetID: String?
    var selectedConfiguration: String?
    var marketingVersionOverride: String?
    var buildNumberOverride: String?
    var workflowID: UUID?

    var configurationName: String { selectedConfiguration ?? configuration.rawValue }

    var configuration: BuildConfiguration = .release
    var destination: BuildDestination = .genericIOS
    var createdAt: Date = .now
    var lastBuiltAt: Date?

    // Optional so projects saved by older versions still decode (synthesized
    // Codable treats a missing Optional key as nil rather than throwing).

    /// Platform detected from the scheme's build settings; nil until detected.
    var detectedPlatform: ProjectPlatform?
    /// User-chosen export format; nil means "use the platform default".
    var exportFormat: ExportFormat?
    /// Replaces the project name in the UI when non-empty.
    var displayNameOverride: String?
    var targetDisplayNames: [String: TargetDisplayName]?
    /// Set once the user picks a custom icon; the file lives at
    /// `AppPaths.projectIcon(for:)`.
    var hasCustomIcon: Bool?
    var targetBundleIcons: [String: TargetBundleIcon]?
    var appIconSourceOverride: String?
    var appIconSourceOverrides: [String: String]?

    func appIconSource(for target: ResolvedTarget) -> String? {
        guard let value = appIconSourceOverrides?[target.appearanceKey] else { return appIconSourceOverride }
        return value.isEmpty ? nil : value
    }

    mutating func setAppIconSource(_ source: String?, for target: ResolvedTarget) {
        var sources = appIconSourceOverrides ?? [:]
        sources[target.appearanceKey] = source ?? (appIconSourceOverride == nil ? nil : "")
        appIconSourceOverrides = sources.isEmpty ? nil : sources
    }

    func appDisplayNameOverride(for target: ResolvedTarget?) -> String? {
        guard let target, let name = targetDisplayNames?[target.appearanceKey] else { return displayNameOverride }
        switch name {
        case .custom(let value): return value
        case .original: return nil
        }
    }

    mutating func setAppDisplayNameOverride(_ value: String?, for target: ResolvedTarget?) {
        guard let target else {
            displayNameOverride = value
            return
        }
        var overrides = targetDisplayNames ?? [:]
        overrides[target.appearanceKey] = value.map(TargetDisplayName.custom)
            ?? (displayNameOverride?.isEmpty == false ? .original : nil)
        targetDisplayNames = overrides.isEmpty ? nil : overrides
    }

    var fileURL: URL { URL(fileURLWithPath: path) }

    /// The name to show: the user's override when set, otherwise the project's
    /// own name.
    var displayName: String {
        let trimmed = (displayNameOverride ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? name : trimmed
    }

    /// A user-supplied icon that wins over the icon extracted from builds.
    var customIconURL: URL? {
        guard hasCustomIcon == true else { return nil }
        let url = AppPaths.projectIcon(for: id)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func bundleIconURL(for target: ResolvedTarget?) -> URL? {
        guard let target, let preference = targetBundleIcons?[target.appearanceKey] else { return customIconURL }
        guard preference == .custom else { return nil }
        let url = AppPaths.projectIcon(for: id, appearanceKey: target.appearanceKey)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    mutating func setBundleIcon(_ custom: Bool, for target: ResolvedTarget?) {
        guard let target else {
            hasCustomIcon = custom
            return
        }
        var icons = targetBundleIcons ?? [:]
        icons[target.appearanceKey] = custom ? .custom : (hasCustomIcon == true ? .original : nil)
        targetBundleIcons = icons.isEmpty ? nil : icons
    }

    /// The build tooling this project uses. Falls back to the legacy
    /// `isWorkspace` flag for projects saved before packages were supported.
    var kind: ProjectKind {
        if let raw = kindRaw, let k = ProjectKind(rawValue: raw) { return k }
        return isWorkspace ? .xcworkspace : .xcodeproj
    }

    var isSwiftPackage: Bool { kind == .swiftPackage }

    /// Directory `xcodebuild`/`swift build` should run in. For a package that's
    /// the package folder itself; for a project it's the folder containing the
    /// `.xcodeproj`/`.xcworkspace`.
    var workingDirectory: URL {
        kind == .swiftPackage ? fileURL : fileURL.deletingLastPathComponent()
    }

    var projectTypeIcon: String {
        switch kind {
        case .xcworkspace: return "square.stack.3d.up"
        case .swiftPackage: return "shippingbox"
        case .xcodeproj: return "hammer"
        }
    }

    /// Detected platform, defaulting to `.unknown` before detection runs.
    var platform: ProjectPlatform { detectedPlatform ?? .unknown }

    var isMac: Bool { platform == .macOS }

    /// The export format to use: the user's choice if valid for the platform,
    /// otherwise the platform's default (IPA for iOS, DMG for macOS).
    var resolvedExportFormat: ExportFormat {
        let allowed = ExportFormat.formats(for: platform)
        if let chosen = exportFormat, allowed.contains(chosen) { return chosen }
        return allowed.first ?? .ipa
    }

    /// Detects `.xcworkspace` vs `.xcodeproj` from a path.
    static func isWorkspacePath(_ path: String) -> Bool {
        path.lowercased().hasSuffix(".xcworkspace")
    }
}
