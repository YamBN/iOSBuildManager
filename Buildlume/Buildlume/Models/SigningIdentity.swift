import CryptoKit
import Foundation

/// A code-signing identity (certificate + private key pair) available in the keychain.
struct SigningIdentity: Codable, Identifiable, Hashable, Sendable {
    var id: String { hash }
    var hash: String
    var name: String
    var expirationDate: Date?

    /// The Organizational Unit of the exact matching Keychain certificate.
    var certificateTeamID: String?
    var teamId: String? { certificateTeamID }

    static func fingerprint(of certificate: Data) -> String {
        Insecure.SHA1.hash(data: certificate).map { String(format: "%02x", $0) }.joined()
    }

    func matches(selector: String) -> Bool {
        if selector.isEmpty || selector == name || (!hash.isEmpty && selector.caseInsensitiveCompare(hash) == .orderedSame) {
            return true
        }
        let families = ["Apple Development", "Apple Distribution", "iPhone Developer", "iPhone Distribution",
                        "Mac Developer", "Developer ID Application", "3rd Party Mac Developer Application", "Mac App Distribution"]
        return families.contains(selector) && name.hasPrefix(selector + ":")
    }

    func supportsSigning(on platform: ProjectPlatform) -> Bool {
        if matches(selector: "iPhone Developer") || matches(selector: "iPhone Distribution") { return platform == .iOS }
        if ["Mac Developer", "Developer ID Application", "3rd Party Mac Developer Application", "Mac App Distribution"]
            .contains(where: { matches(selector: $0) }) { return platform == .macOS }
        return platform != .unknown
    }

    func supportsDevelopment(on platform: ProjectPlatform) -> Bool {
        switch platform {
        case .iOS: matches(selector: "Apple Development") || matches(selector: "iPhone Developer")
        case .macOS: matches(selector: "Apple Development") || matches(selector: "Mac Developer")
        case .unknown: false
        }
    }

    var kind: Kind {
        if name.hasPrefix("Apple Distribution") || name.hasPrefix("iPhone Distribution") { return .distribution }
        if supportsDevelopment(on: .iOS) || supportsDevelopment(on: .macOS) { return .development }
        return .other
    }

    enum Kind: String, Sendable {
        case development = "Development"
        case distribution = "Distribution"
        case other = "Other"

        var systemImage: String {
            switch self {
            case .development: return "hammer.circle"
            case .distribution: return "shippingbox.circle"
            case .other: return "person.badge.key"
            }
        }
    }

    var isExpired: Bool {
        guard let expirationDate else { return false }
        return expirationDate < .now
    }

    var expiresSoon: Bool {
        guard let expirationDate, !isExpired else { return false }
        return expirationDate.timeIntervalSinceNow < 30 * 24 * 3600
    }

    var statusLabel: String {
        if isExpired { return "Expired" }
        if expiresSoon { return "Expiring Soon" }
        return "Valid"
    }
}
