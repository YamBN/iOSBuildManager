import Combine
import Foundation
import SwiftUI

/// The single source of truth for app-wide state. Owns all stores and the
/// build engine, and exposes high-level actions used by views.
@MainActor
final class AppModel: ObservableObject {
    @Published var selection: SidebarSection = .dashboard
    @Published var selectedProjectId: UUID?
    @Published var availableUpdate: AvailableUpdate?
    @Published var inspectedBuildLog: BuildRecord?
    @Published private var distributionDrafts: [UUID: DistributionDraft] = [:]
    @Published private var distributionRequestSelections: [UUID: UUID] = [:]
    /// Whole-percent build progress, mirrored into the menu bar so it's visible
    /// without opening the panel. Nil when no build is running.
    @Published private(set) var buildPercent: Int?

    let settings: SettingsStore
    let projects: ProjectStore
    let history: BuildHistoryStore
    let devices: DeviceStore
    let engine: BuildEngine
    let buildQueue: BuildQueue
    let profiles: ProvisioningProfileStore
    let certificates: CertificateStore
    let branding: BrandingStore
    let github: GitHubStore

    private var deliveryTask: Task<Void, Never>?
    private(set) var activeWorkflowID: UUID?
    private var editingProject = false

    func editProject(_ action: () async throws -> Void) async throws {
        guard !editingProject, !engine.isBuilding else {
            throw BuildError.generic("Wait for the current project edit or build to finish.")
        }
        editingProject = true
        defer { editingProject = false }
        try await action()
    }

    func submitWorkflow(_ request: BuildRequest) throws {
        guard let plan = request.distribution else { return }
        try plan.validateConfiguration()
        try submitQueueCommand(request)
    }

    func resumeBuildQueue() throws {
        try submitQueueCommand(BuildRequest(action: "resume"))
    }

    func cancelBuildRequest(_ id: UUID) throws {
        guard buildQueue.acceptsCommands else {
            throw BuildError.generic(buildQueue.lastError ?? "The build queue is unavailable.")
        }
        if buildQueue.state.jobs.contains(where: { $0.id == id && $0.state == "running" }) {
            if let deliveryTask {
                deliveryTask.cancel()
            } else if engine.currentRequestID == id, engine.isBuilding {
                engine.cancel()
            } else {
                throw BuildError.generic("This request has no active process to cancel.")
            }
        } else {
            try submitQueueCommand(BuildRequest(action: "cancel", targetId: id))
        }
    }

    private func submitQueueCommand(_ request: BuildRequest) throws {
        guard buildQueue.acceptsCommands else {
            throw BuildError.generic(buildQueue.lastError ?? "The build queue is unavailable.")
        }
        try buildQueue.submit(request)
        buildQueue.tick()
        guard let receipt = buildQueue.state.jobs.first(where: { $0.id == request.id }) else {
            throw BuildError.generic(buildQueue.lastError ?? "The build queue has not acknowledged the request.")
        }
        guard receipt.state != "rejected" else {
            throw BuildError.generic(receipt.error ?? "The queue rejected the request.")
        }
    }

    func projectIsQueued(_ project: Project) -> Bool {
        buildQueue.state.jobs.contains {
            ["queued", "running"].contains($0.state) && $0.project?.id == project.id
        }
    }

    var runningQueueRequest: Bool { buildQueue.state.jobs.contains { $0.state == "running" } }

    private var cancellables: Set<AnyCancellable> = []

    init(github: GitHubStore? = nil,
         buildQueue: BuildQueue = BuildQueue(directory: AppPaths.supportURL.appendingPathComponent("Queue"))) {
        AppPaths.ensureDirectories()
        let settings = SettingsStore()
        self.settings = settings
        self.projects = ProjectStore()
        self.history = BuildHistoryStore()
        self.devices = DeviceStore()
        self.engine = BuildEngine()
        self.buildQueue = buildQueue
        self.profiles = ProvisioningProfileStore()
        self.certificates = CertificateStore()
        self.branding = BrandingStore()
        self.github = github ?? GitHubStore(settings: settings)

        // Scene-level modifiers (preferredColorScheme, MenuBarExtra insertion)
        // read nested settings through `model`, so forward the store's change
        // events or the scenes never re-evaluate when a setting flips.
        settings.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Views showing a project's icon read it through this store.
        branding.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Drives the menu bar's live percentage. The engine only calls this
        // when the whole number changes, so the scene re-evaluates at most
        // once per percent instead of on every log line.
        engine.onProgressPercent = { [weak self] percent in
            self?.buildPercent = percent
        }

        buildQueue.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        buildQueue.resolve = { [weak self] request in
            guard let self else { throw BuildError.packagingFailed("Application unavailable.") }
            return try self.resolveBuildRequest(request)
        }
        buildQueue.canStart = { [weak self] _ in
            guard let self else { return false }
            return !self.editingProject && !self.github.isWorking
        }
        self.github.canModifyCheckout = { [weak self] in self?.runningQueueRequest == false && self?.editingProject == false }
        buildQueue.run = { [weak self] job in self?.runQueuedBuild(job) }
        // Hosted tests must not consume a developer's real queue or rewrite launchd.
        guard !AppPaths.isTesting else { return }
        buildQueue.start()

        #if DEBUG
        if ProcessInfo.processInfo.environment["BUILDLUME_SUPPORT_DIRECTORY"] != nil { return }
        #endif

        // Migrate LaunchAgents installed under old bundle identifiers; if one
        // existed and scheduling is still on, re-install it under the current
        // identifier so scheduled builds keep working after the rename.
        Task { [weak self] in
            let hadLegacy = await SchedulerService.removeLegacyAgents()
            // Reinstall an enabled schedule so older direct-build scripts also
            // go through the single queue. Preserve the user's chosen cadence.
            if hadLegacy || self?.settings.settings.scheduledBuildsEnabled == true {
                await self?.applySchedulerSettings()
            }
        }
    }

    // MARK: - Build

    func startBuild(for projectId: UUID) {
        guard let project = projects.project(with: projectId) else { return }
        submitBuild(project: project)
    }

    private func submitBuild(project: Project, clean: Bool = false) {
        do {
            try buildQueue.submit(BuildRequest(projectId: project.id, clean: clean))
        } catch {
            NotificationService.post(title: "Could not queue build", body: error.localizedDescription)
        }
    }

    private func resolveBuildRequest(_ request: BuildRequest) throws -> (Project, AppSettings) {
        try request.distribution?.validateConfiguration()
        if request.distribution != nil, request.installOnDevice == true {
            throw BuildError.generic("Select Connected Apple Device in the distribution destinations for this request.")
        }
        var project: Project
        if let id = request.projectId, request.projectPath == nil,
           let saved = projects.project(with: id) {
            project = saved
        } else if request.projectId == nil, let path = request.projectPath,
                  path.hasPrefix("/"), FileManager.default.fileExists(atPath: path),
                  let location = Self.resolveProjectLocation(URL(fileURLWithPath: path)) {
            if let saved = projects.project(at: location.path, kind: location.kind) {
                project = saved
            } else {
                project = Project(name: location.name, path: location.path,
                                  isWorkspace: location.kind == .xcworkspace)
                project.kindRaw = location.kind.rawValue
                if location.kind == .swiftPackage {
                    project.detectedPlatform = .macOS
                    project.destination = .macOS
                }
            }
        } else {
            throw BuildError.packagingFailed("Supply an existing project ID or an absolute project path.")
        }
        guard FileManager.default.fileExists(atPath: project.path) else {
            throw BuildError.packagingFailed("Project path does not exist.")
        }
        if let scheme = request.scheme { project.selectedScheme = scheme }
        guard let scheme = project.selectedScheme, !scheme.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BuildError.packagingFailed("A scheme/product is required. Pass --scheme or configure the project in the app.")
        }
        if let raw = request.configuration {
            guard let configuration = BuildConfiguration(rawValue: raw) else {
                throw BuildError.packagingFailed("Configuration must be Debug or Release.")
            }
            project.configuration = configuration
            project.selectedConfiguration = nil
        }
        var snapshot = settings.settings
        if request.distribution != nil {
            project.workflowID = request.id
            project.selectedTargetID = request.targetSelection
            project.selectedConfiguration = request.configurationName
            if let destination = request.destination { project.destination = destination }
            if project.isSwiftPackage, !project.destination.isMac {
                throw BuildError.generic("Choose My Mac to build a Swift package.")
            }
            project.detectedPlatform = project.destination.isMac ? .macOS : .iOS
            if let format = request.exportFormat, !ExportFormat.formats(for: project.platform).contains(format) {
                throw BuildError.generic("Choose an export format supported by the selected build destination.")
            }
            project.exportFormat = request.exportFormat
            for value in [request.marketingVersion, request.buildNumber].compactMap({ $0 }) {
                guard !value.isEmpty, value.utf8.count <= 40,
                      value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                          !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) }
                      }) else { throw BuildError.generic("Versions must use numeric components separated by dots.") }
            }
            project.marketingVersionOverride = request.marketingVersion
            project.buildNumberOverride = request.buildNumber
            snapshot.outputURL = AppPaths.supportURL.appendingPathComponent("Distribution Artifacts", isDirectory: true)
            snapshot.keepLatestIPA = false
            snapshot.validateICloudOutput = false
        }
        if project.isMac, project.targetDisplayNames?.isEmpty != false {
            _ = try BuildBrandingService.macBundleFilename(for: project.displayNameOverride)
        }
        if let output = request.outputDirectory {
            guard output.hasPrefix("/") else { throw BuildError.packagingFailed("Output directory must be absolute.") }
            snapshot.outputURL = URL(fileURLWithPath: output, isDirectory: true)
        }
        // Isolate artifacts, including latest.ipa, across projects AND requests.
        // A later build must never overwrite the artifact referenced by a job.
        snapshot.outputURL = snapshot.outputURL
            .appendingPathComponent(project.id.uuidString, isDirectory: true)
            .appendingPathComponent(request.id.uuidString, isDirectory: true)
        // Automatic cleanup may not invalidate another job's artifact receipt.
        snapshot.autoCleanOldBuilds = false
        if projects.project(with: project.id) == nil { projects.upsert(project) }
        return (project, snapshot)
    }

    private func runQueuedBuild(_ job: QueuedBuild) {
        if job.request.action == "retry-delivery" {
            retryDelivery(job)
            return
        }
        guard let project = job.project, let snapshot = job.settings, !engine.isBuilding else {
            if job.request.distribution != nil {
                buildQueue.recordPhases(build: "failed", package: "skipped", artifactPath: nil)
            }
            buildQueue.complete(state: "failed", error: "Build engine unavailable or invalid saved job.")
            return
        }
        if job.request.distribution != nil { activeWorkflowID = job.id }
        if job.request.clean == true { cleanBuildFolder(for: project) }
        if let plan = job.request.distribution, plan.destinations.contains(.github) {
            deliveryTask = Task {
                var checkoutError: String?
                do { try await GitService.verifyReleaseCheckout(for: project, plan: plan) }
                catch { checkoutError = error.localizedDescription }
                let cancelled = Task.isCancelled
                deliveryTask = nil
                if cancelled {
                    buildQueue.recordPhases(build: "cancelled", package: "skipped", artifactPath: nil)
                    buildQueue.complete(state: "cancelled")
                    activeWorkflowID = nil
                    return
                }
                launchQueuedBuild(job, project: project, snapshot: snapshot, checkoutError: checkoutError)
            }
        } else {
            launchQueuedBuild(job, project: project, snapshot: snapshot)
        }
    }

    private func launchQueuedBuild(_ job: QueuedBuild, project: Project, snapshot: AppSettings, checkoutError: String? = nil) {
        engine.onPhaseChanged = { [weak self] phase in
            guard let self, job.request.distribution != nil else { return }
            switch phase {
            case .compiling:
                self.buildQueue.recordPhases(build: "running", package: "pending", artifactPath: nil)
            case .packaging:
                self.buildQueue.recordPhases(build: "succeeded", package: "running", artifactPath: nil)
            }
        }
        engine.onCompletion = { [weak self] status, record, error in
            guard let self else { return }
            self.deliveryTask = Task { @MainActor in
                defer {
                    self.deliveryTask = nil
                    self.activeWorkflowID = nil
                }
                if let plan = job.request.distribution {
                    self.buildQueue.recordPhases(
                        build: self.engine.didCompile ? "succeeded" : status.rawValue,
                        package: record != nil ? "succeeded" : (self.engine.didCompile ? status.rawValue : "skipped"),
                        artifactPath: record?.outputURL.path)
                    if status == .success, let record {
                        let package: Result<String, Error>
                        do {
                            let digest: String
                            if let saved = record.releaseArtifact?.sha256 { digest = saved }
                            else { digest = try await DistributionService.sha256(record.outputURL) }
                            try self.buildQueue.recordPackageChecksum(digest)
                            package = .success(digest)
                        } catch {
                            package = .failure(error)
                        }
                        await DistributionService.deliver(plan, artifact: record.outputURL, perform: { destination, artifact in
                            if destination == .github {
                                if let checkoutError { throw BuildError.generic(checkoutError) }
                                _ = try record.verifiedReleaseArtifact(for: project.id, plan: plan)
                            }
                            return try await self.deliver(destination, plan: plan, artifact: artifact, job: job,
                                                          expectedSHA256: package.get())
                        }, onReceipt: self.buildQueue.recordDelivery)
                    }
                }
                var installation: String?
                if !Task.isCancelled, status == .success, job.request.installOnDevice == true, let path = record?.appPath {
                    installation = await self.installQueuedDeviceBuild(at: path, destination: project.destination)
                }
                let result = Task.isCancelled ? "cancelled" : (status == .success ? "succeeded" : status.rawValue)
                self.buildQueue.complete(state: result,
                    artifactPath: record?.outputURL.path, error: error, installResult: installation)
            }
        }
        engine.startBuild(project: project, requestID: job.id, settings: snapshot, history: history, projectStore: projects)
    }

    private func installQueuedDeviceBuild(at path: String, destination: BuildDestination) async -> String {
        guard destination != .macOS, destination != .genericIOSSimulator else {
            return "Skipped: installation requires an iOS device build."
        }
        await devices.refresh()
        let device: BuildDestination?
        if case .connectedDevice(let id, _) = destination {
            device = devices.devices.first { $0.id == "device:" + id }
        } else {
            device = devices.devices.first
        }
        guard case .connectedDevice(let id, _)? = device else { return "No matching connected device; install manually." }
        do {
            try await DeviceStore.validatePackagedApp(at: URL(fileURLWithPath: path), for: id)
            try Task.checkCancellation()
            try await devices.install(appPath: path, deviceId: id)
            return "installed"
        } catch {
            return "Install failed: \(error.localizedDescription)"
        }
    }

    private func retryDelivery(_ job: QueuedBuild) {
        guard let path = job.artifactPath, let plan = job.request.distribution,
              FileManager.default.isReadableFile(atPath: path) else {
            buildQueue.complete(state: "failed", error: "The original package is no longer readable.")
            return
        }
        activeWorkflowID = job.id
        deliveryTask = Task {
            defer {
                deliveryTask = nil
                activeWorkflowID = nil
            }
            await DistributionService.deliver(plan, artifact: URL(fileURLWithPath: path), perform: { destination, artifact in
                try await self.deliver(destination, plan: plan, artifact: artifact, job: job,
                                       expectedSHA256: job.packageSHA256)
            }, onReceipt: buildQueue.recordDelivery)
            let results = buildQueue.state.jobs.first(where: { $0.id == job.id })?.delivery ?? []
            let failed = results.contains { $0.state == "failed" }
            buildQueue.complete(state: Task.isCancelled ? "cancelled" : failed ? "failed" : "succeeded",
                artifactPath: path, error: failed ? "A distribution destination could not complete delivery." : nil)
        }
    }

    private func deliver(_ destination: DistributionDestination, plan: DistributionPlan,
                         artifact: URL, job: QueuedBuild, expectedSHA256: String?) async throws -> DistributionOutcome {
        switch destination {
        case .local, .external, .network, .iCloud:
            let folder: URL
            if destination == .iCloud {
                folder = try await DistributionService.inspectFolder(for: .iCloud) { try plan.iCloudFolder() }
            } else {
                guard let path = plan.folders[destination] else { throw BuildError.generic("Destination folder is unavailable.") }
                folder = URL(fileURLWithPath: path, isDirectory: true)
                if destination == .local {
                    try await DistributionService.inspectFolder(for: destination) { try destination.validateFolder(folder) }
                }
            }
            let recovery = buildQueue.state.copyRecoveryRequests(for: job, destination: destination, using: plan)
            let output = try await DistributionService.copy(artifact, to: folder, requestID: job.id, destination: destination,
                                                             expectedSHA256: expectedSHA256, recoveryRequestIDs: recovery)
            let detail = output.deletingLastPathComponent().lastPathComponent == job.id.uuidString
                ? "Copied to " + output.path : "Verified existing copy at " + output.path
            let upload = destination == .iCloud ? await ICloudUpload.inspect(output) : nil
            return DistributionOutcome(detail: detail, copiedPath: output.path, iCloudUpload: upload)
        case .github:
            let digest = try await DistributionService.sha256(artifact)
            if let expectedSHA256, digest != expectedSHA256 {
                throw BuildError.generic("The package no longer matches the original release artifact.")
            }
            if job.request.action == "retry-delivery" {
                guard digest == job.releaseArtifactSHA256 else {
                    throw BuildError.generic("The package no longer matches the original release artifact.")
                }
            } else {
                guard let project = job.project else { throw BuildError.generic("The project for this release is unavailable.") }
                try await GitService.verifyReleaseCheckout(for: project, plan: plan)
                try buildQueue.recordReleaseCheckpoint(sha256: digest)
            }
            try Task.checkCancellation()
            let detail = try await github.deliverRelease(plan, artifact: artifact, sha256: digest, savedReleaseID: job.remoteReleaseID) { id in
                try self.buildQueue.recordReleaseCheckpoint(sha256: digest, remoteID: id)
            }
            return DistributionOutcome(detail: detail)
        case .device:
            guard let id = plan.deviceID, artifact.pathExtension == "ipa",
                  let destination = job.project?.destination, !destination.isMac, destination != .genericIOSSimulator else {
                throw BuildError.generic("Device installation needs an iOS device build.")
            }
            return try await IPAPackager.withDeviceApp(in: artifact, expectedSHA256: job.deviceArtifactSHA256 ?? expectedSHA256) { app, digest in
                try await DeviceStore.validatePackagedApp(at: app, for: id)
                try self.buildQueue.recordDeviceArtifact(sha256: digest)
                try Task.checkCancellation()
                let outcome = try await self.devices.install(appPath: app.path, deviceId: id,
                                                             policy: plan.deviceInstallPolicy ?? .firstInstallOnly)
                return DistributionOutcome(detail: outcome == .updated ? "Existing app updated on the device." : "App installed on the device.")
            }
        }
    }

    @discardableResult
    func refreshICloudUpload(for job: QueuedBuild, receipt: DistributionReceipt) async throws -> ICloudUpload {
        let url: URL
        if let path = receipt.copiedPath {
            url = URL(fileURLWithPath: path)
        } else if let artifact = job.artifactPath {
            // Older receipts used the fixed folder and the same request subdirectory.
            url = AppPaths.defaultOutputURL.appendingPathComponent(job.id.uuidString, isDirectory: true)
                .appendingPathComponent(URL(fileURLWithPath: artifact).lastPathComponent)
        } else {
            throw BuildError.generic("The copied package path is unavailable.")
        }
        let upload = await ICloudUpload.inspect(url)
        try Task.checkCancellation()
        return try buildQueue.updateICloudUpload(upload, jobID: job.id)
    }

    var selectedProject: Project? {
        guard let id = selectedProjectId else { return nil }
        return projects.project(with: id)
    }

    func selectedDistributionRequest(for projectID: UUID) -> UUID? {
        distributionRequestSelections[projectID]
    }

    func selectDistributionRequest(_ requestID: UUID?, for projectID: UUID) {
        distributionRequestSelections[projectID] = requestID
    }

    private func registeredDistributionProject(for requestID: UUID?) -> UUID? {
        guard let requestID, let job = buildQueue.state.jobs.first(where: { $0.id == requestID }),
              let projectID = job.distributionProjectID, projects.project(with: projectID) != nil else { return nil }
        return projectID
    }

    func canOpenDistributionRequest(_ requestID: UUID?) -> Bool {
        registeredDistributionProject(for: requestID) != nil
    }

    func openDistributionRequest(_ requestID: UUID) {
        guard let projectID = registeredDistributionProject(for: requestID) else { return }
        selectDistributionRequest(requestID, for: projectID)
        selectedProjectId = projectID
        selection = .distribution
    }

    func distributionDraft(for project: Project) -> DistributionDraft {
        distributionDrafts[project.id] ?? DistributionDraft(project: project)
    }

    func updateDistributionDraft(_ draft: DistributionDraft, projectID: UUID) {
        guard projects.project(with: projectID) != nil, distributionDrafts[projectID] != draft else { return }
        distributionDrafts[projectID] = draft
    }

    // MARK: - Signing health

    /// Soonest-expiring signing asset (provisioning profile or certificate),
    /// used to warn on the dashboard about the free-Apple-ID 7-day treadmill.
    var signingHealth: SigningHealth {
        var items: [(name: String, date: Date)] = []
        for p in profiles.profiles { if let d = p.expirationDate { items.append((p.name, d)) } }
        for c in certificates.identities { if let d = c.expirationDate { items.append((c.name, d)) } }
        guard let soonest = items.min(by: { $0.date < $1.date }) else {
            return SigningHealth(level: .unknown, name: nil, expirationDate: nil, daysRemaining: nil)
        }
        let days = Calendar.current.dateComponents([.day], from: .now, to: soonest.date).day ?? 0
        let level: SigningHealth.Level
        if soonest.date < .now {
            level = .expired
        } else if days <= 3 {
            level = .expiringSoon
        } else {
            level = .ok
        }
        return SigningHealth(level: level, name: soonest.name, expirationDate: soonest.date, daysRemaining: days)
    }

    /// Refreshes the signing stores so `signingHealth` is current.
    func refreshSigning() async {
        await profiles.refresh()
        await certificates.refresh()
    }

    // MARK: - Update check

    /// Checks GitHub Releases for a newer version and populates
    /// `availableUpdate` if there is one. `force: true` (an explicit "Check
    /// Now" click) bypasses both the auto-check setting and a previously
    /// skipped version; the silent launch-time check respects both.
    @discardableResult
    func checkForUpdates(force: Bool = false) async -> AvailableUpdate? {
        guard force || settings.settings.checkForUpdatesAutomatically else { return nil }
        guard let update = await UpdateCheckService.checkForUpdate(currentVersion: AppVersion.version) else { return nil }
        guard force || update.version != settings.settings.skippedUpdateVersion else { return nil }
        availableUpdate = update
        return update
    }

    /// Remembers the given version so it's never shown again (until a newer one ships).
    func skipUpdate(_ version: String) {
        settings.settings.skippedUpdateVersion = version
        availableUpdate = nil
    }

    // MARK: - Projects

    /// Adds a project from a chosen `.xcodeproj`/`.xcworkspace`/`Package.swift`
    /// or a folder containing one. Returns nil if nothing buildable is found.
    @discardableResult
    func addProject(from url: URL) -> Project? {
        guard let resolved = Self.resolveProjectLocation(url) else { return nil }
        if let existing = projects.project(at: resolved.path, kind: resolved.kind) {
            selectedProjectId = existing.id
            return existing
        }
        var project = Project(
            name: resolved.name,
            path: resolved.path,
            isWorkspace: resolved.kind == .xcworkspace
        )
        project.kindRaw = resolved.kind.rawValue
        if resolved.kind == .swiftPackage {
            // We build packages for macOS and default to a DMG.
            project.detectedPlatform = .macOS
            project.exportFormat = .dmg
            project.destination = .macOS
        }
        projects.upsert(project)
        selectedProjectId = project.id
        return project
    }

    /// Resolves a user-picked URL to a concrete buildable location and its kind.
    /// Accepts a project/workspace bundle, a `Package.swift`, or a folder that
    /// contains any of those.
    static func resolveProjectLocation(_ url: URL) -> (kind: ProjectKind, path: String, name: String)? {
        guard url.isFileURL else { return nil }
        let url = url.standardizedFileURL.resolvingSymlinksInPath()
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        switch url.pathExtension.lowercased() {
        case "xcworkspace" where isDir.boolValue:
            return (.xcworkspace, url.path, url.deletingPathExtension().lastPathComponent)
        case "xcodeproj" where isDir.boolValue:
            return (.xcodeproj, url.path, url.deletingPathExtension().lastPathComponent)
        default:
            break
        }
        if url.lastPathComponent == "Package.swift", !isDir.boolValue {
            let dir = url.deletingLastPathComponent()
            return (.swiftPackage, dir.path, dir.lastPathComponent)
        }
        guard isDir.boolValue else { return nil }
        var manifestIsDirectory: ObjCBool = false
        if fm.fileExists(atPath: url.appendingPathComponent("Package.swift").path, isDirectory: &manifestIsDirectory),
           !manifestIsDirectory.boolValue {
            return (.swiftPackage, url.path, url.lastPathComponent)
        }
        let contents = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let ordered = contents.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for kind in [ProjectKind.xcworkspace, .xcodeproj] {
            for child in ordered where child.pathExtension.lowercased() == kind.rawValue {
                guard (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let concrete = child.standardizedFileURL.resolvingSymlinksInPath()
                if concrete.pathExtension.lowercased() == kind.rawValue {
                    return (kind, concrete.path, concrete.deletingPathExtension().lastPathComponent)
                }
            }
        }
        return nil
    }

    func deleteProject(_ project: Project) {
        projects.remove(project)
        distributionDrafts.removeValue(forKey: project.id)
        if selectedProjectId == project.id { selectedProjectId = nil }
    }

    /// Deletes the app-managed DerivedData for a project ("Clean Build Folder").
    func cleanBuildFolder(for project: Project) {
        try? FileManager.default.removeItem(at: AppPaths.derivedData(for: project))
    }

    /// Clean build folder, then build from scratch.
    func rebuild(projectId: UUID) {
        guard let project = projects.project(with: projectId) else { return }
        submitBuild(project: project, clean: true)
    }

    /// Installs the latest successful build onto the first connected device,
    /// reporting the outcome via a notification (used from the menu bar panel,
    /// where there's no room for a device-picker UI).
    func installLatestOnFirstDevice() {
        Task {
            await devices.refresh()
            guard case .connectedDevice(let id, let name)? = devices.devices.first else {
                NotificationService.post(
                    title: "No device connected",
                    body: "Connect your iPhone via USB or Wi-Fi and trust this Mac."
                )
                return
            }
            let message = await installLatestBuildOnDevice(deviceId: id)
            NotificationService.post(title: name, body: message)
        }
    }

    // MARK: - Devices

    /// Installs the most recent successful build's `.app` onto a connected device.
    /// Returns a user-facing result message.
    @discardableResult
    func installLatestBuildOnDevice(deviceId: String) async -> String {
        guard let build = history.mostRecentSuccess, let appPath = build.appPath,
              FileManager.default.fileExists(atPath: appPath)
        else {
            return "No built app available. Build a project first."
        }
        do {
            try await devices.install(appPath: appPath, deviceId: deviceId)
            return "Installed \(build.projectName) on device."
        } catch {
            return "Install failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Build history

    /// Prunes build history to the configured retention count and deletes
    /// stale versioned IPAs for every project represented in history.
    func cleanOldBuilds() {
        history.prune(to: settings.settings.keepBuildHistoryCount)
        let projectNames = Set(history.builds.map(\.projectName))
        for name in projectNames {
            AutoClean.runNow(settings: settings.settings, projectName: name)
        }
    }

    // MARK: - Scheduler

    func applySchedulerSettings() async {
        guard settings.settings.scheduledBuildsEnabled,
              let id = settings.settings.scheduledProjectId,
              let project = projects.project(with: id)
        else {
            try? await SchedulerService.disable()
            return
        }
        do {
            try await SchedulerService.enable(project: project, settings: settings.settings)
        } catch {
            // Surface in UI via the automation view's error binding is handled there.
        }
    }
}
