import Foundation

/// A provisioning profile installed in an Xcode or MobileDevice profile directory.
struct ProvisioningProfile: Codable, Identifiable, Hashable, Sendable {
    var id: String { uuid }
    var name: String
    var uuid: String
    var teamName: String
    var teamId: String
    var expirationDate: Date?
    var kind: Kind
    var fileURL: URL
    var applicationIdentifier: String?
    var platforms: [String]?
    var certificateFingerprints: Set<String>?

    func matches(bundleID: String, team: String, platform: ProjectPlatform) -> Bool {
        let profilePlatforms = Set((platforms ?? []).map { $0.lowercased() })
        let platformMatches: Bool
        switch platform {
        case .macOS: platformMatches = !profilePlatforms.isDisjoint(with: ["osx", "macos"])
        case .iOS: platformMatches = profilePlatforms.contains("ios")
        case .unknown: platformMatches = false
        }
        guard platformMatches, expirationDate.map({ $0 > .now }) == true, teamId == team, let applicationIdentifier,
              let separator = applicationIdentifier.firstIndex(of: "."), !bundleID.isEmpty else { return false }
        let pattern = applicationIdentifier[applicationIdentifier.index(after: separator)...]
        return Self.matchesPattern(pattern, value: bundleID)
    }

    func matchesSignedApplicationID(_ signedID: String, bundleID: String) -> Bool {
        guard let pattern = applicationIdentifier, let separator = signedID.firstIndex(of: "."),
              signedID[signedID.index(after: separator)...] == bundleID else { return false }
        return Self.matchesPattern(pattern[...], value: signedID)
    }

    private static func matchesPattern(_ pattern: Substring, value: String) -> Bool {
        if pattern.last == "*" { return value.hasPrefix(pattern.dropLast()) }
        return pattern == value
    }

    enum Kind: String, Codable, Sendable {
        case development = "Development"
        case adHoc = "Ad Hoc"
        case appStore = "App Store"
        case enterprise = "Enterprise"

        var systemImage: String {
            switch self {
            case .development: return "hammer.circle"
            case .adHoc: return "iphone.circle"
            case .appStore: return "shippingbox.circle"
            case .enterprise: return "building.2.crop.circle"
            }
        }
    }

    var isExpired: Bool {
        guard let expirationDate else { return false }
        return expirationDate < .now
    }

    var expiresSoon: Bool {
        guard let expirationDate, !isExpired else { return false }
        return expirationDate.timeIntervalSinceNow < 14 * 24 * 3600
    }

    var statusLabel: String {
        if expirationDate == nil { return "Expiration unavailable" }
        if isExpired { return "Expired" }
        if expiresSoon { return "Expiring Soon" }
        return "Valid"
    }
}

extension ResolvedTarget {
    func matchingProfiles(_ profiles: [ProvisioningProfile], team candidateTeam: String) -> [ProvisioningProfile] {
        guard !isIOSSimulator else { return [] }
        return profiles.filter { $0.matches(bundleID: bundleIdentifier, team: candidateTeam, platform: platform) }
    }

    func signingAvailability(profiles: [ProvisioningProfile], identities: [SigningIdentity]) -> String {
        if settings["CODE_SIGNING_ALLOWED"]?.uppercased() == "NO" { return "Signing disabled by build settings" }
        if isIOSSimulator { return "iOS Simulator build" }
        if identity == "-" { return "Ad-hoc signature configured" }
        if team.isEmpty { return "Team unassigned" }

        let matchingIdentities = identities.filter {
            $0.teamId == team && !$0.isExpired && $0.supportsSigning(on: platform) && $0.matches(selector: identity)
        }
        guard !matchingIdentities.isEmpty else { return "No valid local identity matches the target settings" }

        if signingStyle == "Manual", !profile.isEmpty {
            let configuredProfiles = matchingProfiles(profiles, team: team).filter {
                $0.name == profile || $0.uuid.caseInsensitiveCompare(profile) == .orderedSame
            }
            guard !configuredProfiles.isEmpty else { return "Configured profile unavailable for this target" }
            let fingerprints = Set(matchingIdentities.map { $0.hash.lowercased() })
            if configuredProfiles.contains(where: { $0.certificateFingerprints?.isDisjoint(with: fingerprints) == false }) {
                return "Local identity and profile match · signed build verification pending"
            }
            if configuredProfiles.contains(where: { $0.certificateFingerprints == nil }) {
                return "Configured profile certificate membership unavailable"
            }
            return "Configured profile does not include a matching local identity"
        }
        if signingStyle == "Manual", platform == .iOS { return "Manual signing requires a device provisioning profile" }
        return "Local identity available · signed build verification pending"
    }
}
