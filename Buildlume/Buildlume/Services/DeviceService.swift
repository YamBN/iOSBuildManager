import Foundation

enum DeviceInstallPolicy: String, Codable, Sendable {
    case firstInstallOnly
    case allowUpdate
}

enum DeviceInstallOutcome: Equatable {
    case installed
    case updated
}

/// A paired device that is currently unreachable (powered off, locked away,
/// or not on the same network). Shown for context only — never offered as an
/// install destination.
struct OfflineDevice: Identifiable, Hashable, Sendable {
    var id: String  // hardware UDID
    var name: String
    var model: String?
    var canProbe = false
}

/// Discovers physical iOS devices via `xcrun devicectl list devices` (JSON).
///
/// devicectl is also the tool used for installs, so its view of the world is
/// the accurate one. The store excludes simulators and checks paired devices
/// that CoreDevice can reach by opening a tunnel on demand.
@MainActor
final class DeviceStore: ObservableObject {
    /// Devices that can receive a direct install right now.
    @Published private(set) var devices: [BuildDestination] = []
    /// Paired devices that are currently unreachable.
    @Published private(set) var offlineDevices: [OfflineDevice] = []
    @Published private(set) var isRefreshing: Bool = false
    @Published var lastError: String?

    func refresh() async {
        isRefreshing = true
        lastError = nil
        defer { isRefreshing = false }

        do {
            let result = try await Self.fetchDevices()
            devices = result.connected
            offlineDevices = result.offline
        } catch {
            lastError = error.localizedDescription
            devices = []
            offlineDevices = []
        }
    }

    /// All selectable destinations: generic ones plus reachable devices.
    var allDestinations: [BuildDestination] {
        BuildDestination.defaults + devices
    }

    nonisolated static func validatePackagedApp(at app: URL, for deviceID: String) async throws {
        try Task.checkCancellation()
        guard try XcodeBuildService.signingInformation(at: app)?.certificate != nil else {
            throw BuildError.generic("Device installation needs an Apple signing identity.")
        }
        guard let signing = try XcodeBuildService.signingInformation(at: app, strict: true) else {
            throw BuildError.generic("The packaged app or its nested code has an invalid signature.")
        }
        guard let bundleID = BuildBrandingService.readPlist(at: app.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String,
              !bundleID.isEmpty else {
            throw BuildError.generic("The packaged app’s bundle identifier is unavailable.")
        }
        let profile = app.appendingPathComponent("embedded.mobileprovision")
        guard let values = try? profile.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else {
            throw BuildError.generic("Device installation needs an embedded iOS provisioning profile.")
        }
        try await ProvisioningProfileStore.validateEmbeddedProfile(at: profile, bundleID: bundleID,
                                                                   deviceID: deviceID, signing: signing)
        try Task.checkCancellation()
    }

    /// Installs a built `.app` onto a connected device via `devicectl`.
    /// Requires the app to already be signed with a profile valid for that device.
    @discardableResult
    func install(appPath: String, deviceId: String, policy: DeviceInstallPolicy? = nil) async throws -> DeviceInstallOutcome {
        let inventory = try await Self.deviceInventory()
        let checkable = Self.probeCandidates(inventory.offline).contains { $0.id.caseInsensitiveCompare(deviceId) == .orderedSame }
        if !Self.containsDevice(deviceId, in: inventory.connected) {
            guard checkable, await Self.answersConnectionProbe(deviceId) else {
                try Task.checkCancellation()
                throw BuildError.generic("The selected iPhone or iPad is unreachable. Reconnect it before retrying.")
            }
        }
        let outcome: DeviceInstallOutcome
        if let policy {
            let app = URL(fileURLWithPath: appPath, isDirectory: true)
            guard let bundleID = BuildBrandingService.readPlist(at: app.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String,
                  !bundleID.isEmpty else { throw BuildError.generic("The packaged app’s bundle identifier is unavailable.") }
            let installed = try await Self.query(["device", "info", "apps", "--device", deviceId,
                                                  "--include-all-apps", "--bundle-id", bundleID], timeout: 10)
            outcome = try Self.checkInstallPolicy(policy, bundleID: bundleID, installedApps: installed)
        } else {
            outcome = .installed
        }
        try Task.checkCancellation()
        for try await _ in ShellRunner.stream(
            command: "/usr/bin/xcrun",
            arguments: ["devicectl", "device", "install", "app", "--device", deviceId, "--timeout", "120", appPath],
            throwOnNonZero: true
        ) {}
        return outcome
    }

    nonisolated static func checkInstallPolicy(_ policy: DeviceInstallPolicy, bundleID: String,
                                               installedApps data: Data) throws -> DeviceInstallOutcome {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let info = root["info"] as? [String: Any], info["outcome"] as? String == "success",
              let result = root["result"] as? [String: Any],
              let apps = result["apps"] as? [[String: Any]] else {
            throw BuildError.generic("CoreDevice could not verify whether this app is already installed.")
        }
        if let echoed = result["matchingBundleIdentifier"] as? String, echoed != bundleID {
            throw BuildError.generic("CoreDevice returned results for a different app.")
        }
        let identifiers = apps.compactMap { $0["bundleIdentifier"] as? String }
        guard identifiers.count == apps.count, identifiers.allSatisfy({ !$0.isEmpty }) else {
            throw BuildError.generic("CoreDevice returned an incomplete app inventory.")
        }
        guard identifiers.contains(bundleID) else { return .installed }
        guard policy == .allowUpdate else {
            throw BuildError.generic("This app is already installed. Submit a request with Allow Updating an Existing App to replace it.")
        }
        return .updated
    }

    nonisolated static func fetchDevices() async throws -> (connected: [BuildDestination], offline: [OfflineDevice]) {
        let inventory = try await deviceInventory()
        let confirmed = await withTaskGroup(of: OfflineDevice?.self, returning: [OfflineDevice].self) { group in
            for device in probeCandidates(inventory.offline) {
                group.addTask { await answersConnectionProbe(device.id) ? device : nil }
            }
            var reachable: [OfflineDevice] = []
            for await device in group { if let device { reachable.append(device) } }
            return reachable
        }
        try Task.checkCancellation()
        let ids = Set(confirmed.map { $0.id.lowercased() })
        return (inventory.connected + confirmed.sorted(by: { $0.id < $1.id }).map { .connectedDevice(id: $0.id, name: $0.name) },
                inventory.offline.filter { !ids.contains($0.id.lowercased()) })
    }

    private nonisolated static func containsDevice(_ id: String, in devices: [BuildDestination]) -> Bool {
        devices.contains {
            guard case .connectedDevice(let udid, _) = $0 else { return false }
            return udid.caseInsensitiveCompare(id) == .orderedSame
        }
    }

    private nonisolated static func probeCandidates(_ devices: [OfflineDevice]) -> [OfflineDevice] {
        devices.filter(\.canProbe)
    }

    private nonisolated static func answersConnectionProbe(_ id: String) async -> Bool {
        guard let data = try? await query(["device", "info", "lockState", "--device", id], timeout: 6),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let info = root["info"] as? [String: Any], info["outcome"] as? String == "success",
              let result = root["result"] as? [String: Any],
              let identifier = result["deviceIdentifier"] as? String, !identifier.isEmpty else { return false }
        return true
    }

    private nonisolated static func query(_ arguments: [String], timeout: Int) async throws -> Data {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("devicectl-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        let output = directory.appendingPathComponent("result.json")
        for try await _ in ShellRunner.stream(command: "/usr/bin/xcrun",
            arguments: ["devicectl"] + arguments + ["--timeout", String(timeout), "--json-output", output.path]) {}
        try Task.checkCancellation()
        return try Data(contentsOf: output)
    }

    private nonisolated static func deviceInventory() async throws -> (connected: [BuildDestination], offline: [OfflineDevice]) {
        let data = try await query(["list", "devices"], timeout: 10)
        guard let inventory = parseInventory(data) else { throw BuildError.generic("CoreDevice did not return a device inventory.") }
        return inventory
    }

    /// Parses `devicectl list devices --json-output` content. Devices with an
    /// active tunnel become install destinations; paired-but-unreachable ones
    /// are reported separately.
    nonisolated static func parse(devicectlJSON data: Data) -> (connected: [BuildDestination], offline: [OfflineDevice]) {
        parseInventory(data) ?? ([], [])
    }

    private nonisolated static func parseInventory(_ data: Data) -> (connected: [BuildDestination], offline: [OfflineDevice])? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let result = root["result"] as? [String: Any],
              let entries = result["devices"] as? [[String: Any]]
        else { return nil }

        var connected: [BuildDestination] = []
        var offline: [OfflineDevice] = []

        for entry in entries {
            let properties = entry["properties"] as? [String: Any]
            let hardware = (entry["hardwareProperties"] as? [String: Any] ?? [:])
                .merging(properties?["hardware"] as? [String: Any] ?? [:]) { _, current in current }
            let state = (entry["deviceProperties"] as? [String: Any] ?? [:])
                .merging(properties?["state"] as? [String: Any] ?? [:]) { _, current in current }
            let connection = (entry["connectionProperties"] as? [String: Any] ?? [:])
                .merging(properties?["connection"] as? [String: Any] ?? [:]) { _, current in current }

            let reality = (hardware["reality"] as? String)?.lowercased()
            let transport = (connection["transportType"] as? String)?.lowercased()
            let platform = (hardware["platform"] as? String)?.lowercased()
            let model = hardware["marketingName"] as? String
            let product = (hardware["productType"] as? String) ?? model ?? ""
            guard let udid = hardware["udid"] as? String, !udid.isEmpty, reality != "simulated", transport != "samemachine",
                  platform == "ios" || platform == "ipados" || (platform == nil && (product.hasPrefix("iPhone") || product.hasPrefix("iPad")))
            else { continue }
            let name = (state["name"] as? String) ?? model ?? "Unknown Device"
            let tunnelState = ((connection["state"] ?? connection["tunnelState"]) as? String)?.lowercased()
            let pairing = ((connection["pairingState"] ?? state["pairingState"]) as? String)?.lowercased()
            if tunnelState == "connected", pairing == nil || pairing == "paired" {
                connected.append(.connectedDevice(id: udid, name: name))
            } else {
                let canProbe = pairing == "paired" && ["disconnected", "available"].contains(tunnelState ?? "")
                    && ["localnetwork", "wired", "usb"].contains(transport ?? "")
                offline.append(OfflineDevice(
                    id: udid,
                    name: name,
                    model: model,
                    canProbe: canProbe
                ))
            }
        }
        var seen = Set<String>()
        let uniqueConnected = connected.filter {
            guard case .connectedDevice(let id, _) = $0 else { return false }
            return seen.insert(id.lowercased()).inserted
        }
        return (uniqueConnected, offline.sorted { $0.canProbe && !$1.canProbe }.filter { seen.insert($0.id.lowercased()).inserted })
    }
}
