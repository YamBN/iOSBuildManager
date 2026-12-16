import Foundation
import SwiftUI

/// Top-level sidebar destinations.
enum SidebarSection: String, CaseIterable, Identifiable, Hashable {
    case dashboard, builds, distribution, profiles, certificates, devices, settings, logs

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: return "Dashboard"
        case .builds: return "Builds"
        case .distribution: return "GitHub & Distribution"
        case .profiles: return "Profiles & Projects"
        case .certificates: return "Certificates"
        case .devices: return "Devices"
        case .settings: return "Settings"
        case .logs: return "Logs"
        }
    }

    var systemImage: String {
        switch self {
        case .dashboard: return "cube"
        case .builds: return "shippingbox"
        case .distribution: return "chevron.left.forwardslash.chevron.right"
        case .profiles: return "doc.badge.gearshape"
        case .certificates: return "checkmark.seal"
        case .devices: return "iphone"
        case .settings: return "gearshape"
        case .logs: return "scroll"
        }
    }
}
