import Darwin
import Foundation

/// Local, versioned command contract used by the CLI and the scheduler.
struct BuildRequest: Codable, Equatable {
    var version: Int = 1
    var id: UUID = UUID()
    var action: String = "enqueue"
    var projectId: UUID?
    var projectPath: String?
    var scheme: String?
    var configuration: String?
    var outputDirectory: String?
    var targetId: UUID?
    var clean: Bool? = nil
    var installOnDevice: Bool? = nil
    var targetSelection: String?
    var configurationName: String?
    var destination: BuildDestination?
    var exportFormat: ExportFormat?
    var marketingVersion: String?
    var buildNumber: String?
    var distribution: DistributionPlan?
}

struct QueuedBuild: Codable, Identifiable {
    var id: UUID { request.id }
    var request: BuildRequest
    var project: Project?
    var settings: AppSettings?
    var state: String = "queued"
    var createdAt: Date = .now
    var startedAt: Date?
    var finishedAt: Date?
    var artifactPath: String?
    var packageSHA256: String?
    var error: String?
    var installResult: String?
    var buildPhase: String?
    var packagePhase: String?
    var delivery: [DistributionReceipt]?
    var releaseArtifactSHA256: String?
    var remoteReleaseID: Int?
    var deviceArtifactSHA256: String?

    var distributionProjectID: UUID? {
        guard request.action == "enqueue", request.distribution != nil else { return nil }
        return project?.id ?? request.projectId
    }

    var retryableDestinations: [DistributionDestination] {
        guard ["succeeded", "interrupted", "cancelled", "failed"].contains(state),
              packagePhase == "succeeded", artifactPath != nil else { return [] }
        let destinations = request.distribution?.destinations ?? []
        return destinations.filter { destination in
            (destination.usesFolder || destination == .iCloud
                || (destination == .github && releaseArtifactSHA256 != nil)
                || (destination == .device && deviceArtifactSHA256 != nil))
                && delivery?.first(where: { $0.destination == destination })?.state != "succeeded"
        }
    }

}

struct BuildQueueState: Codable {
    var version = 1
    var paused = false
    var jobs: [QueuedBuild] = []
    var requestsForInspection: [QueuedBuild] {
        let requests = jobs.reversed().filter {
            $0.request.action == "enqueue"
                || ($0.request.action == "retry-delivery" && ["queued", "running", "interrupted"].contains($0.state))
        }
        let interruption = paused ? requests.first { $0.state == "interrupted" } : nil
        let running = requests.filter { $0.state == "running" }
        let waiting = requests.reversed().filter { $0.state == "queued" }
        let important = (interruption.map { [$0] } ?? []) + running + waiting
        let visible = Set(important.map(\.id))
        return important + requests.filter { !visible.contains($0.id) }
    }

    func distributionRequests(for projectID: UUID) -> [QueuedBuild] {
        jobs.reversed().filter { $0.distributionProjectID == projectID }
    }

    func delivery(for job: QueuedBuild, destination: DistributionDestination)
        -> (attempt: QueuedBuild, receipt: DistributionReceipt?) {
        let attempt = latestDeliveryRetry(for: job.id, destination: destination) ?? job
        return (attempt, attempt.delivery?.first { $0.destination == destination })
    }

    func copyRecoveryRequests(for job: QueuedBuild, destination: DistributionDestination,
                              using plan: DistributionPlan) -> [UUID] {
        guard job.request.action == "retry-delivery", let original = job.request.targetId,
              job.packageSHA256 != nil else { return [] }
        func selectedPath(_ plan: DistributionPlan) -> String? {
            let path = plan.folders[destination] ?? (destination == .iCloud ? AppPaths.defaultOutputURL.path : nil)
            return path.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL.path }
        }
        guard let folder = selectedPath(plan) else { return [] }
        return jobs.reversed().compactMap { previous in
            guard (previous.id == original || previous.request.action == "retry-delivery" && previous.request.targetId == original),
                  ["succeeded", "failed", "interrupted", "cancelled"].contains(previous.state),
                  let previousPlan = previous.request.distribution, previousPlan.destinations.contains(destination),
                  selectedPath(previousPlan) == folder else { return nil }
            return previous.id
        }
    }

    func latestDeliveryRetry(for parent: UUID, destination: DistributionDestination) -> QueuedBuild? {
        jobs.last {
            $0.request.action == "retry-delivery" && $0.request.targetId == parent &&
                $0.request.distribution?.destinations.contains(destination) == true && $0.state != "rejected"
        }
    }

}

/// One durable queue shared by GUI, CLI and scheduled requests. Only the process
/// holding worker.lock may read commands or start work. Persist BEFORE running.
/// A crash leaves running work interrupted and pauses dispatch for inspection.
@MainActor
final class BuildQueue: ObservableObject {
    @Published private(set) var state = BuildQueueState()
    @Published private(set) var lastError: String?
    var resolve: ((BuildRequest) throws -> (Project, AppSettings))?
    var run: ((QueuedBuild) -> Void)?
    var canStart: ((QueuedBuild) -> Bool)?
    private let directory: URL
    private var lockFD: Int32 = -1
    private var timer: Task<Void, Never>?
    private var activeId: UUID?
    private var healthy = true
    var ownsWorker: Bool { lockFD >= 0 }
    var acceptsCommands: Bool { ownsWorker && healthy }
    var pendingCount: Int { state.jobs.filter { $0.state == "queued" }.count }
    var inbox: URL { directory.appendingPathComponent("inbox", isDirectory: true) }
    private var stateURL: URL { directory.appendingPathComponent("state.json") }

    init(directory: URL) { self.directory = directory }

    deinit {
        timer?.cancel()
        if lockFD >= 0 { close(lockFD) }
    }

    func start(poll: Bool = true) {
        guard !ownsWorker else { return }
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let fd = open(directory.appendingPathComponent("worker.lock").path,
                          O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw failure("Cannot open queue lock.") }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                lastError = "Another Buildlume instance owns the queue."
                return
            }
            lockFD = fd
            if FileManager.default.fileExists(atPath: stateURL.path) {
                state = try JSONDecoder().decode(BuildQueueState.self, from: Data(contentsOf: stateURL))
                guard state.version == 1 else { throw failure("Unsupported queue version.") }
            }
            var recovered = state
            for i in recovered.jobs.indices where recovered.jobs[i].state == "running" {
                recovered.jobs[i].state = "interrupted"
                recovered.jobs[i].finishedAt = .now
                recovered.jobs[i].error = "Worker stopped before reporting completion. Check for orphan build processes before resuming."
                if ["preparing", "running"].contains(recovered.jobs[i].buildPhase ?? "") {
                    recovered.jobs[i].buildPhase = "interrupted"
                }
                if recovered.jobs[i].packagePhase == "running" {
                    recovered.jobs[i].packagePhase = "interrupted"
                } else if recovered.jobs[i].packagePhase == "pending" {
                    recovered.jobs[i].packagePhase = "skipped"
                }
                recovered.jobs[i].delivery = recovered.jobs[i].delivery?.map { receipt in
                    receipt.state == "running"
                        ? DistributionReceipt(destination: receipt.destination, state: "interrupted", detail: "Check the destination before retrying.")
                        : receipt
                }
                recovered.paused = true
            }
            try commit(recovered)
            if poll {
                timer = Task { [weak self] in
                    while !Task.isCancelled {
                        self?.tick()
                        try? await Task.sleep(nanoseconds: 500_000_000)
                    }
                }
            }
        } catch { stopOnError(error) }
    }

    /// Also used by GUI actions: publish an atomic command for the single owner.
    func submit(_ request: BuildRequest) throws {
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(request)
        let url = inbox.appendingPathComponent(request.id.uuidString + ".json")
        let temporary = inbox.appendingPathComponent(".request-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .atomic)
        try FileManager.default.linkItem(at: temporary, to: url)
    }

    func tick() {
        guard ownsWorker, healthy else { return }
        do {
            let urls = try FileManager.default.contentsOfDirectory(at: inbox,
                includingPropertiesForKeys: [.creationDateKey]).filter { $0.pathExtension == "json" }
                .sorted {
                    let a = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                    let b = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                    return a == b ? $0.lastPathComponent < $1.lastPathComponent : a < b
                }
            for url in urls {
                // Bad requests get a durable rejection; they never block later commands.
                let request: BuildRequest
                do {
                    let data = try Data(contentsOf: url)
                    guard data.count <= 65_536 else { throw failure("Request exceeds 64 KiB.") }
                    request = try JSONDecoder().decode(BuildRequest.self, from: data)
                    guard UUID(uuidString: url.deletingPathExtension().lastPathComponent) == request.id else {
                        throw failure("Request ID must match its filename.")
                    }
                } catch {
                    let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) ?? UUID()
                    if !state.jobs.contains(where: { $0.id == id }) {
                        var next = state
                        next.jobs.append(QueuedBuild(request: BuildRequest(id: id), state: "rejected",
                                                     finishedAt: .now, error: "Malformed request."))
                        try commit(next)
                    }
                    try FileManager.default.removeItem(at: url)
                    continue
                }
                if !state.jobs.contains(where: { $0.id == request.id }) {
                    try accept(request)
                }
                // Receipt is already durable, so a crash here cannot duplicate execution.
                try FileManager.default.removeItem(at: url)
            }
            guard activeId == nil, !state.paused, let run,
                  let index = state.jobs.firstIndex(where: { $0.state == "queued" }),
                  canStart?(state.jobs[index]) != false else { return }
            var next = state
            next.jobs[index].state = "running"
            next.jobs[index].startedAt = .now
            if next.jobs[index].request.action == "enqueue", next.jobs[index].request.distribution != nil {
                next.jobs[index].buildPhase = "preparing"
                next.jobs[index].packagePhase = "pending"
            }
            try commit(next)
            activeId = state.jobs[index].id
            run(state.jobs[index])
        } catch { stopOnError(error) }
    }

    private func accept(_ request: BuildRequest) throws {
        var next = state
        var job = QueuedBuild(request: request)
        do {
            guard request.version == 1 else { throw failure("Unsupported request version.") }
            if let plan = request.distribution, plan.destinations.contains(.github),
               next.jobs.contains(where: {
                   ["queued", "running"].contains($0.state)
                       && $0.request.distribution?.repository?.lowercased() == plan.repository?.lowercased()
                       && $0.request.distribution?.releaseTag == plan.releaseTag
               }) {
                throw failure("A job already owns this GitHub release tag.")
            }
            switch request.action {
            case "enqueue":
                guard let resolve else { throw failure("Build resolver unavailable.") }
                let (project, settings) = try resolve(request)
                job.project = project
                job.settings = settings
            case "retry-delivery":
                guard let original = next.jobs.first(where: { $0.id == request.targetId }),
                      original.request.action == "enqueue",
                      let project = original.project, request.projectId == project.id,
                      let path = original.artifactPath, let plan = request.distribution,
                      Set(plan.destinations).isSubset(of: Set(original.retryableDestinations)),
                      !plan.destinations.contains(where: { destination in
                          next.latestDeliveryRetry(for: original.id, destination: destination)?
                              .delivery?.first(where: { $0.destination == destination })?.state == "succeeded"
                      }),
                      FileManager.default.isReadableFile(atPath: path) else {
                    throw failure("The packaged artifact or its retryable delivery is unavailable.")
                }
                guard !next.jobs.contains(where: {
                    ["queued", "running"].contains($0.state) && $0.project?.id == project.id
                }) else {
                    throw failure("A request is already queued for this project.")
                }
                if plan.destinations.contains(.github) {
                    guard var archived = original.request.distribution else {
                        throw failure("The original GitHub release settings are unavailable.")
                    }
                    archived.destinations = [.github]
                    archived.folders = [:]
                    archived.deviceID = nil
                    archived.deviceInstallPolicy = nil
                    guard plan == archived else {
                        throw failure("A GitHub retry must use the original release settings.")
                    }
                    job.releaseArtifactSHA256 = original.releaseArtifactSHA256
                    job.remoteReleaseID = next.latestDeliveryRetry(for: original.id, destination: .github)?.remoteReleaseID
                        ?? original.remoteReleaseID
                }
                if plan.destinations.contains(.device) {
                    guard let originalDevice = original.request.distribution?.deviceID, plan.deviceID == originalDevice else {
                        throw failure("A device retry must use the original device.")
                    }
                    guard (plan.deviceInstallPolicy ?? .firstInstallOnly)
                        == (original.request.distribution?.deviceInstallPolicy ?? .firstInstallOnly) else {
                        throw failure("A device retry must use the original installation policy.")
                    }
                    job.deviceArtifactSHA256 = original.deviceArtifactSHA256
                }
                try plan.validateConfiguration()
                job.project = project
                job.artifactPath = path
                job.packageSHA256 = original.packageSHA256
                job.buildPhase = original.buildPhase
                job.packagePhase = original.packagePhase
            case "cancel":
                guard let i = next.jobs.firstIndex(where: { $0.id == request.targetId }),
                      next.jobs[i].state == "queued" else {
                    throw failure("Only queued jobs can be cancelled. Use the app to stop an active build.")
                }
                next.jobs[i].state = "cancelled"
                next.jobs[i].finishedAt = .now
                job.state = "completed"
                job.finishedAt = .now
            case "resume":
                next.paused = false
                job.state = "completed"
                job.finishedAt = .now
            default: throw failure("Unknown action.")
            }
        } catch {
            job.state = "rejected"
            job.error = error.localizedDescription
            job.finishedAt = .now
        }
        next.jobs.append(job)
        try commit(next)
    }

    func recordPhases(build: String, package: String, artifactPath: String?) {
        updateActive { job in
            job.buildPhase = build
            job.packagePhase = package
            job.artifactPath = artifactPath
        }
    }

    func recordPackageChecksum(_ sha256: String) throws {
        guard healthy, let id = activeId, let index = state.jobs.firstIndex(where: { $0.id == id }),
              state.jobs[index].packagePhase == "succeeded", state.jobs[index].artifactPath != nil else {
            throw failure("Cannot save the packaged artifact checksum.")
        }
        var next = state
        next.jobs[index].packageSHA256 = sha256
        do { try commit(next) }
        catch { stopOnError(error); throw error }
    }

    func recordReleaseCheckpoint(sha256: String, remoteID: Int? = nil) throws {
        guard healthy, let id = activeId, let index = state.jobs.firstIndex(where: { $0.id == id }) else {
            throw failure("Cannot save the GitHub release checkpoint.")
        }
        var next = state
        next.jobs[index].releaseArtifactSHA256 = sha256
        if let remoteID { next.jobs[index].remoteReleaseID = remoteID }
        do { try commit(next) }
        catch {
            stopOnError(error)
            throw error
        }
    }

    func recordDeviceArtifact(sha256: String) throws {
        guard healthy, let id = activeId, let index = state.jobs.firstIndex(where: { $0.id == id }) else {
            throw failure("Cannot save the device package checksum.")
        }
        var next = state
        next.jobs[index].deviceArtifactSHA256 = sha256
        do { try commit(next) }
        catch {
            stopOnError(error)
            throw error
        }
    }

    func recordDelivery(_ receipt: DistributionReceipt) {
        updateActive { job in
            var results = job.delivery ?? []
            results.removeAll { $0.destination == receipt.destination }
            results.append(receipt)
            job.delivery = results
        }
    }

    @discardableResult
    func updateICloudUpload(_ upload: ICloudUpload, jobID: UUID) throws -> ICloudUpload {
        guard ownsWorker, healthy else { throw failure("The build queue is unavailable.") }
        guard let job = state.jobs.firstIndex(where: { $0.id == jobID }),
              let receipt = state.jobs[job].delivery?.firstIndex(where: {
                  $0.destination == .iCloud && $0.state == "succeeded"
              }) else { throw failure("There is no completed iCloud copy to check.") }
        let saved = state.jobs[job].delivery?[receipt].iCloudUpload
        let merged = saved?.merging(upload) ?? upload
        if merged == saved { return merged }
        var next = state
        next.jobs[job].delivery?[receipt].iCloudUpload = merged
        try commit(next)
        return merged
    }

    private func updateActive(_ update: (inout QueuedBuild) -> Void) {
        guard healthy, let id = activeId, let index = state.jobs.firstIndex(where: { $0.id == id }) else { return }
        do {
            var next = state
            update(&next.jobs[index])
            try commit(next)
        } catch { stopOnError(error) }
    }

    func complete(state result: String, artifactPath: String? = nil, error: String? = nil,
                  installResult: String? = nil) {
        guard let id = activeId, let i = state.jobs.firstIndex(where: { $0.id == id }) else { return }
        do {
            var next = state
            next.jobs[i].state = result
            next.jobs[i].finishedAt = .now
            next.jobs[i].artifactPath = artifactPath
            next.jobs[i].error = error
            next.jobs[i].installResult = installResult
            try commit(next)
            activeId = nil
        } catch { stopOnError(error) }
    }

    private func commit(_ next: BuildQueueState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(next).write(to: stateURL, options: .atomic)
        state = next
    }

    private func stopOnError(_ error: Error) {
        healthy = false
        lastError = "Queue stopped: \(error.localizedDescription)"
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "BuildQueue", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
