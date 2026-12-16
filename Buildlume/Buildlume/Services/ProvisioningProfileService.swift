import AppKit
import Foundation
import UniformTypeIdentifiers

/// Discovers and imports profiles using Xcode and MobileDevice profile directories.
@MainActor
final class ProvisioningProfileStore: ObservableObject {
    @Published private(set) var profiles: [ProvisioningProfile] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var isImporting = false
    @Published private(set) var importMessage: String?
    @Published var lastError: String?

    enum ImportResult: Equatable, Sendable {
        case installed
        case alreadyInstalled
    }

    var primaryTeamName: String? { profiles.first?.teamName }
    var primaryTeamId: String? { profiles.first?.teamId }

    func refresh() async {
        isRefreshing = true
        lastError = nil
        defer { isRefreshing = false }
        do {
            profiles = try await Self.scan()
        } catch {
            lastError = error.localizedDescription
            profiles = []
        }
    }

    func importProfile() async {
        guard !isImporting else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["mobileprovision", "provisionprofile"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Import"
        guard panel.runModal() == .OK else { return }

        isImporting = true
        defer { isImporting = false }
        importMessage = nil
        lastError = nil
        let lines = try? await ShellRunner.collect(command: XcodeBuildService.xcodebuildPath, arguments: ["-version"])
        let major = lines?.first(where: { $0.hasPrefix("Xcode ") })?.dropFirst("Xcode ".count)
            .split(separator: ".").first.flatMap { Int($0) }
        var installed = 0
        var alreadyInstalled = 0
        var errors: [String] = []
        for url in panel.urls {
            do {
                switch try await Self.install(from: url, xcodeMajor: major) {
                case .installed: installed += 1
                case .alreadyInstalled: alreadyInstalled += 1
                }
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        await refresh()
        if !errors.isEmpty { lastError = ([lastError].compactMap { $0 } + errors).joined(separator: "\n") }
        if installed > 0 || alreadyInstalled > 0 {
            importMessage = [installed > 0 ? "Profiles imported: \(installed)" : nil,
                             alreadyInstalled > 0 ? "Already installed: \(alreadyInstalled)" : nil]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }

    func remove(_ profile: ProvisioningProfile) {
        try? FileManager.default.removeItem(at: profile.fileURL)
        profiles.removeAll { $0.id == profile.id }
    }

    // MARK: - Static helpers

    nonisolated static var directories: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent("Library/Developer/Xcode/UserData/Provisioning Profiles", isDirectory: true),
            home.appendingPathComponent("Library/MobileDevice/Provisioning Profiles", isDirectory: true)
        ]
    }

    nonisolated static func scan() async throws -> [ProvisioningProfile] {
        var results: [String: ProvisioningProfile] = [:]
        var failures: [Error] = []
        for directory in directories {
            let entries: [URL]
            do { entries = try profileFiles(in: directory) }
            catch { failures.append(error); continue }
            for url in entries {
                if let profile = try? await parse(fileURL: url), results[profile.uuid.uppercased()] == nil {
                    results[profile.uuid.uppercased()] = profile
                }
            }
        }
        if results.isEmpty, let failure = failures.first { throw failure }
        return results.values.sorted { ($0.expirationDate ?? .distantPast) > ($1.expirationDate ?? .distantPast) }
    }

    nonisolated static func install(from sourceURL: URL, xcodeMajor: Int?,
                                    currentDirectory: URL = directories[0], legacyDirectory: URL = directories[1]) async throws -> ImportResult {
        let suffix = sourceURL.pathExtension.lowercased()
        guard ["mobileprovision", "provisionprofile"].contains(suffix) else {
            throw BuildError.generic("Choose a provisioning profile file.")
        }
        let data = try Data(contentsOf: sourceURL)
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let copy = staging.appendingPathComponent("Profile").appendingPathExtension(suffix)
        try data.write(to: copy, options: .withoutOverwriting)
        let payload = try payloadDictionary(await decodedPlistData(at: copy))
        guard let rawUUID = payload["UUID"] as? String, let id = UUID(uuidString: rawUUID),
              let team = (payload["TeamIdentifier"] as? [String])?.first, !team.isEmpty,
              (payload["ExpirationDate"] as? Date).map({ $0 > .now }) == true else {
            throw BuildError.generic("Choose a valid, unexpired provisioning profile.")
        }

        let directory = xcodeMajor.map { $0 < 16 } == true ? legacyDirectory : currentDirectory
        var identical = false
        for folder in [currentDirectory, legacyDirectory] {
            for existing in try profileFiles(in: folder) {
                if try Data(contentsOf: existing) == data {
                    identical = identical || folder == directory
                } else {
                    let installedProfile = try? await parse(fileURL: existing)
                    if UUID(uuidString: existing.deletingPathExtension().lastPathComponent) == id
                        || installedProfile.flatMap({ UUID(uuidString: $0.uuid) }) == id {
                        throw BuildError.generic("A different profile with the same identifier is installed.")
                    }
                }
            }
        }
        if identical { return .alreadyInstalled }

        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(id.uuidString).appendingPathExtension(suffix)
        let temporaryDirectory = directory.appendingPathComponent(".Buildlume-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temporaryDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temporaryDirectory) }
        let staged = temporaryDirectory.appendingPathComponent("Profile")
        try data.write(to: staged, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
        do { try fm.linkItem(at: staged, to: destination) }
        catch {
            if fm.fileExists(atPath: destination.path) {
                guard try Data(contentsOf: destination) == data else {
                    throw BuildError.generic("A different profile with the same identifier is installed.")
                }
                return .alreadyInstalled
            }
            throw error
        }
        return .installed
    }

    private nonisolated static func profileFiles(in directory: URL) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { ["mobileprovision", "provisionprofile"].contains($0.pathExtension.lowercased()) }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
    }

    /// Decodes a `.mobileprovision` (a CMS/PKCS#7-signed plist) via `security cms -D`.
    nonisolated static func parse(fileURL: URL) async throws -> ProvisioningProfile {
        let data = try await decodedPlistData(at: fileURL)
        return try parsePayload(data, fileURL: fileURL)
    }

    nonisolated static func parsePayload(_ data: Data, fileURL: URL) throws -> ProvisioningProfile {
        try profile(from: payloadDictionary(data), fileURL: fileURL)
    }

    nonisolated static func validateEmbeddedProfile(at fileURL: URL, bundleID: String, deviceID: String,
                                                   signing: XcodeBuildService.SigningInformation) async throws {
        let data = try await decodedPlistData(at: fileURL)
        try validateEmbeddedPayload(data, fileURL: fileURL, bundleID: bundleID, deviceID: deviceID, signing: signing)
    }

    nonisolated static func validateEmbeddedPayload(_ data: Data, fileURL: URL, bundleID: String, deviceID: String,
                                                   signing: XcodeBuildService.SigningInformation) throws {
        let plist = try payloadDictionary(data)
        let profile = profile(from: plist, fileURL: fileURL)
        guard profile.expirationDate.map({ $0 > .now }) == true else {
            throw BuildError.generic("The embedded iOS provisioning profile is expired or has no valid expiration date.")
        }
        guard profile.kind != .appStore else {
            throw BuildError.generic("The embedded App Store profile does not support direct device installation.")
        }
        guard let team = signing.teamID, let signedID = signing.applicationIdentifier,
              profile.matches(bundleID: bundleID, team: team, platform: .iOS),
              profile.matchesSignedApplicationID(signedID, bundleID: bundleID) else {
            throw BuildError.generic("The embedded iOS provisioning profile does not match the app’s signed team and application identifier.")
        }
        guard let certificate = signing.certificate,
              profile.certificateFingerprints?.contains(SigningIdentity.fingerprint(of: certificate)) == true else {
            throw BuildError.generic("The embedded iOS provisioning profile does not authorize the app’s signing certificate.")
        }
        let provisioned = (plist["ProvisionedDevices"] as? [String]) ?? []
        guard (plist["ProvisionsAllDevices"] as? Bool) == true ||
                  provisioned.contains(where: { $0.caseInsensitiveCompare(deviceID) == .orderedSame }) else {
            throw BuildError.generic("The embedded iOS provisioning profile does not include the selected device.")
        }
    }

    private nonisolated static func payloadDictionary(_ data: Data) throws -> [String: Any] {
        guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            throw BuildError.generic("Could not read the provisioning profile.")
        }
        return plist
    }

    private nonisolated static func profile(from plist: [String: Any], fileURL: URL) -> ProvisioningProfile {
        let name = plist["Name"] as? String ?? fileURL.deletingPathExtension().lastPathComponent
        let uuid = plist["UUID"] as? String ?? fileURL.deletingPathExtension().lastPathComponent
        let teamName = plist["TeamName"] as? String ?? "Unknown Team"
        let teamId = (plist["TeamIdentifier"] as? [String])?.first ?? "—"
        let expiration = plist["ExpirationDate"] as? Date

        let entitlements = plist["Entitlements"] as? [String: Any]
        let getTaskAllow = (entitlements?["get-task-allow"] as? Bool)
            ?? (entitlements?["com.apple.security.get-task-allow"] as? Bool) ?? false
        let provisionsAllDevices = (plist["ProvisionsAllDevices"] as? Bool) ?? false
        let hasDevices = (plist["ProvisionedDevices"] as? [String])?.isEmpty == false

        let kind: ProvisioningProfile.Kind
        if getTaskAllow {
            kind = .development
        } else if provisionsAllDevices {
            kind = .enterprise
        } else if hasDevices {
            kind = .adHoc
        } else {
            kind = .appStore
        }

        return ProvisioningProfile(
            name: name,
            uuid: uuid,
            teamName: teamName,
            teamId: teamId,
            expirationDate: expiration,
            kind: kind,
            fileURL: fileURL,
            applicationIdentifier: (entitlements?["application-identifier"] ?? entitlements?["com.apple.application-identifier"]) as? String,
            platforms: plist["Platform"] as? [String],
            certificateFingerprints: (plist["DeveloperCertificates"] as? [Data]).map { certificates in
                Set(certificates.map(SigningIdentity.fingerprint(of:)))
            }
        )
    }

    private nonisolated static func decodedPlistData(at fileURL: URL) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            Task.detached(priority: .userInitiated) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
                process.arguments = ["cms", "-D", "-i", fileURL.path]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: BuildError.generic("Failed to decode \(fileURL.lastPathComponent)."))
                }
            }
        }
    }
}
