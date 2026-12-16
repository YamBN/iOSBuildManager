import AppKit
import Foundation

/// Applies a project's custom icon and display name to a freshly built `.app`,
/// before it gets packaged, so the app you actually install carries them.
///
/// Editing a bundle invalidates its code signature, so anything changed here is
/// re-signed afterwards with the identity it already had (entitlements
/// preserved). Unsigned products remain unsigned.
enum BuildBrandingService {
    /// Icon slot sizes an `.icns` needs, as (pixel size, iconset filename).
    static let icnsSlots: [(size: Int, name: String)] = [
        (16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
        (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
        (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
        (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
        (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png"),
    ]

    /// Applies branding, returning log lines describing what changed.
    /// Does nothing (and returns no lines) when the project has no overrides.
    ///
    /// Takes the icon as a URL rather than an image because `NSImage` isn't
    /// `Sendable`; it's loaded here, off the caller's actor.
    static func apply(
        iconURL: URL?,
        displayName: String?,
        to appURL: URL,
        isMac: Bool,
        marketingVersion: String? = nil,
        buildNumber: String? = nil
    ) async throws -> [String] {
        let name = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let icon = iconURL.flatMap { NSImage(contentsOf: $0) }
        if iconURL != nil && icon == nil { throw BuildError.generic("The custom icon could not be read.") }
        guard icon != nil || !name.isEmpty || marketingVersion != nil || buildNumber != nil else { return [] }

        let originalSignature = try XcodeBuildService.signingInformation(at: appURL)
        var log: [String] = []
        let plistURL = infoPlistURL(in: appURL, isMac: isMac)
        guard var plist = readPlist(at: plistURL) else {
            throw BuildError.generic("Could not read Info.plist for customization.")
        }

        if !name.isEmpty {
            plist["CFBundleDisplayName"] = name
            plist["CFBundleName"] = name
            try updateLocalizedNames(name, in: appURL, isMac: isMac)
            log.append("▸ Set the app display name.")
        }
        if let marketingVersion { plist["CFBundleShortVersionString"] = marketingVersion }
        if let buildNumber { plist["CFBundleVersion"] = buildNumber }

        if let icon {
            if isMac {
                try applyMacIcon(icon, to: appURL, plist: &plist)
                log.append("▸ Applied a standard macOS icon (.icns).")
            } else {
                let count = try applyIOSIcons(icon, in: appURL)
                guard count > 0 else {
                    throw BuildError.generic("Xcode did not produce replaceable legacy icon images. Edit the project’s app icon asset instead.")
                }
                log.append("▸ Replaced \(count) legacy iOS icon images.")
            }
        }

        guard writePlist(plist, to: plistURL) else {
            throw BuildError.generic("Could not write the customized Info.plist.")
        }

        if let originalSignature {
            guard let identifier = originalSignature.signingIdentifier else {
                throw BuildError.generic("The original signing identifier could not be read.")
            }
            let identity = originalSignature.certificate.map(SigningIdentity.fingerprint(of:)) ?? "-"
            let timestamp = originalSignature.timestamped ? "--timestamp" : "--timestamp=none"
            // codesign ignores preserve-metadata for linker-signed products.
            try await runCodesign(["--force", "--sign", identity, timestamp, "--identifier", identifier,
                                   "--preserve-metadata=entitlements,requirements,flags,runtime", appURL.path])
            let verified = try XcodeBuildService.signingInformation(at: appURL, strict: true)
            guard verified == originalSignature else {
                throw BuildError.generic("The customized app’s signing information differs from the original. The customized product was not packaged.")
            }
            log.append("▸ Re-signed with the original identity and verified entitlements and nested signatures.")
        }
        return log
    }

    static func infoPlistURL(in appURL: URL, isMac: Bool) -> URL {
        appURL.appendingPathComponent(isMac ? "Contents/Info.plist" : "Info.plist")
    }

    static func macBundleFilename(for displayName: String?) throws -> String? {
        let name = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        guard !name.hasPrefix("."), name.utf8.count <= 251,
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/:").union(.controlCharacters)) == nil else {
            throw BuildError.generic("Choose a macOS app name that can be used as a visible application filename.")
        }
        return name + ".app"
    }

    private static func updateLocalizedNames(_ name: String, in appURL: URL, isMac: Bool) throws {
        let root = isMac ? appURL.appendingPathComponent("Contents/Resources", isDirectory: true) : appURL
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return }
        let localizations = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
            .filter { $0.pathExtension == "lproj" }
        for locale in localizations {
            let table = locale.appendingPathComponent("InfoPlist.strings")
            guard fm.fileExists(atPath: table.path) else { continue }
            let localeValues = try locale.resourceValues(forKeys: keys)
            let tableValues = try table.resourceValues(forKeys: keys)
            guard localeValues.isDirectory == true, localeValues.isSymbolicLink == false,
                  tableValues.isRegularFile == true, tableValues.isSymbolicLink == false,
                  table.resolvingSymlinksInPath().pathComponents.starts(with: appURL.resolvingSymlinksInPath().pathComponents),
                  var values = readPlist(at: table) else {
                throw BuildError.generic("Could not safely update the localized app name in \(locale.lastPathComponent).")
            }
            guard values["CFBundleDisplayName"] != nil || values["CFBundleName"] != nil else { continue }
            values["CFBundleDisplayName"] = name
            values["CFBundleName"] = name
            let data = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
            try data.write(to: table, options: .atomic)
        }
    }

    static func compiledIconName(in appURL: URL, isMac: Bool) -> String? {
        guard let plist = readPlist(at: infoPlistURL(in: appURL, isMac: isMac)) else { return nil }
        let groups = plist["CFBundleIcons"] as? [String: Any]
        let primary = groups?["CFBundlePrimaryIcon"] as? [String: Any]
        if let name = (primary?["CFBundleIconName"] ?? plist["CFBundleIconName"]) as? String, !name.isEmpty {
            return name
        }
        if let file = plist["CFBundleIconFile"] as? String, !file.isEmpty {
            return (file as NSString).pathExtension == "icns" ? (file as NSString).deletingPathExtension : file
        }
        return nil
    }

    // MARK: - macOS icon

    /// Writes an `.icns` into the bundle and points Info.plist at it.
    ///
    /// `CFBundleIconName` (the asset-catalog icon) takes precedence over
    /// `CFBundleIconFile`, so it has to be removed for the replacement to win.
    private static func applyMacIcon(_ icon: NSImage, to appURL: URL, plist: inout [String: Any]) throws {
        let resources = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)

        let icns = try makeICNS(from: icon)
        try icns.write(to: resources.appendingPathComponent("AppIcon.icns"), options: .atomic)

        plist["CFBundleIconFile"] = "AppIcon"
        plist.removeValue(forKey: "CFBundleIconName")
    }

    /// Builds `.icns` bytes by writing an iconset and running `iconutil`.
    static func makeICNS(from icon: NSImage) throws -> Data {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("icns-\(UUID().uuidString)", isDirectory: true)
        let iconset = workDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)
        try fm.createDirectory(at: iconset, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        for slot in icnsSlots {
            guard let data = BrandingStore.pngData(from: icon, pixelSize: slot.size) else {
                throw BuildError.packagingFailed("Could not render icon at \(slot.size)px")
            }
            try data.write(to: iconset.appendingPathComponent(slot.name))
        }

        let output = workDir.appendingPathComponent("AppIcon.icns")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
        process.arguments = ["-c", "icns", iconset.path, "-o", output.path]
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0, let data = try? Data(contentsOf: output) else {
            throw BuildError.packagingFailed("iconutil could not build the .icns")
        }
        return data
    }

    // MARK: - iOS icons

    /// Overwrites each icon PNG already in the bundle, keeping its filename and
    /// pixel dimensions so `Info.plist` keeps resolving it. Returns how many
    /// were replaced.
    @discardableResult
    static func applyIOSIcons(_ icon: NSImage, in appURL: URL) throws -> Int {
        let targets = iconFileURLs(in: appURL)
        var replaced = 0
        for url in targets {
            guard let pixels = pixelSize(of: url) else { continue }
            guard let data = BrandingStore.pngData(from: icon, pixelSize: pixels) else { continue }
            try data.write(to: url, options: .atomic)
            replaced += 1
        }
        return replaced
    }

    /// Icon PNGs flattened at the bundle root, which is where iOS keeps the
    /// primary app icon regardless of the asset catalog.
    static func iconFileURLs(in appURL: URL) -> [URL] {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(at: appURL, includingPropertiesForKeys: nil) else { return [] }
        return contents.filter { url in
            guard url.pathExtension.lowercased() == "png" else { return false }
            return url.deletingPathExtension().lastPathComponent.lowercased().hasPrefix("appicon")
        }
    }

    /// Square pixel dimension of a PNG, read from metadata.
    static func pixelSize(of url: URL) -> Int? {
        guard let rep = NSImageRep(contentsOf: url) else { return nil }
        let pixels = max(rep.pixelsWide, rep.pixelsHigh)
        return pixels > 0 ? pixels : nil
    }

    // MARK: - Re-signing

    private static func runCodesign(_ arguments: [String]) async throws {
        do {
            for try await _ in ShellRunner.stream(command: "/usr/bin/codesign", arguments: arguments) {}
        } catch {
            throw BuildError.generic("Could not preserve and verify the application’s original signature. The customized product was not packaged.")
        }
    }

    // MARK: - plist helpers

    static func readPlist(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        else { return nil }
        return plist
    }

    @discardableResult
    static func writePlist(_ plist: [String: Any], to url: URL) -> Bool {
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else {
            return false
        }
        return (try? data.write(to: url, options: .atomic)) != nil
    }
}
