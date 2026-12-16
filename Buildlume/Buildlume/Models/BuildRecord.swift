import Foundation

/// A completed (or in-progress) build, persisted into build history.
struct BuildRecord: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var projectId: UUID
    var projectName: String
    var scheme: String
    var configuration: String
    var version: String
    var buildNumber: String
    var date: Date
    var sizeBytes: Int64
    var status: BuildStatus
    var outputURL: URL
    var appPath: String?
    var durationSeconds: Double
    var log: String?
    var requestID: UUID?
    var appearanceKey: String?
    var releaseArtifact: ReleaseArtifact?

    struct ReleaseArtifact: Codable, Hashable, Sendable {
        let checkout: GitService.ReleaseCheckout
        let sha256: String

        @MainActor
        func withVerifiedPackage<Value>(at url: URL, perform: @MainActor (URL) async throws -> Value) async throws -> Value {
            try await DistributionService.withArtifactSnapshot(url) { snapshot in
                guard try await DistributionService.sha256(snapshot) == sha256 else {
                    throw BuildError.generic("The package no longer matches the saved build.")
                }
                return try await perform(snapshot)
            }
        }
    }

    func verifiedReleaseArtifact(for projectID: UUID, plan: DistributionPlan) throws -> ReleaseArtifact {
        guard projectId == projectID, status == .success, let releaseArtifact,
              releaseArtifact.checkout.matches(repository: plan.repository, revision: plan.expectedRevision) else {
            throw BuildError.generic("Choose a build with a verified package from this repository and commit.")
        }
        return releaseArtifact
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    var formattedDuration: String {
        if durationSeconds < 1 { return "<1s" }
        if durationSeconds < 60 {
            return String(format: "%.0fs", durationSeconds)
        }
        let m = Int(durationSeconds) / 60
        let s = Int(durationSeconds) % 60
        return String(format: "%dm %ds", m, s)
    }

    var fileName: String { outputURL.lastPathComponent }
}
