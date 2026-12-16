import Foundation
import SwiftUI

/// Pure, testable logic for turning "how long has this build been running"
/// into a progress estimate — `xcodebuild` doesn't expose a real percentage,
/// so this approximates one from the project's own build history.
enum BuildProgressEstimator {
    /// Fallback estimate used for a project's first build, before there's any
    /// history to average — keeps a moving percentage bar on screen instead of
    /// a bare spinner. It self-corrects once real durations are recorded.
    static let defaultExpectedDuration: Double = 60

    /// Mean of the last few successful build durations, or nil with no history.
    static func expectedDuration(from recentDurations: [Double]) -> Double? {
        guard !recentDurations.isEmpty else { return nil }
        return recentDurations.reduce(0, +) / Double(recentDurations.count)
    }

    /// Progress in 0...1, capped short of 100% since a build isn't done until
    /// it's actually done — the last stretch just sits at the cap instead of
    /// lying about completion. Nil expected duration means "unknown" (caller
    /// should show an indeterminate spinner instead of a percentage).
    static func progress(elapsed: TimeInterval, expected: Double?) -> Double? {
        guard let expected, expected > 0 else { return nil }
        return min(0.95, max(0, elapsed / expected))
    }

    /// "1:05" style elapsed-time label for the UI.
    static func formattedElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// Drives a single build: runs `xcodebuild`, streams logs into `@Published`
/// state, then packages the resulting `.app` into an IPA and records history.
@MainActor
final class BuildEngine: ObservableObject {
    enum Phase { case compiling, packaging }

    @Published private(set) var status: BuildStatus = .idle
    @Published private(set) var logLines: [String] = []
    @Published private(set) var currentProjectName: String?
    @Published private(set) var lastError: String?
    @Published private(set) var buildStartedAt: Date?
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    /// 0...1 estimate, or nil when there's no build history to estimate from
    /// (shows an indeterminate spinner instead of a percentage).
    @Published private(set) var estimatedProgress: Double?

    /// Called with the whole-percent progress while building, and with nil when
    /// it stops. Only fires when the number actually changes, so the menu bar
    /// status item isn't re-rendered on every log line or timer tick.
    var onProgressPercent: ((Int?) -> Void)?
    var onPhaseChanged: ((Phase) -> Void)?
    private var lastReportedPercent: Int?

    /// Delivered only after packaging/history and process cleanup have finished.
    var onCompletion: ((BuildStatus, BuildRecord?, String?) -> Void)?
    private var completedRecord: BuildRecord?
    private(set) var didCompile = false
    private var selectedApp: URL?
    private var selectedBundleIcon: URL?
    private var selectedAppearanceKey: String?

    private var process: Process?
    private var consumerTask: Task<Void, Never>?
    private var progressTicker: Task<Void, Never>?
    private var isCancelling = false
    private var expectedDuration: Double?

    private weak var history: BuildHistoryStore?
    private weak var projectStore: ProjectStore?
    private var currentProject: Project?
    private var currentSettings: AppSettings?
    private(set) var currentRequestID: UUID?

    var isBuilding: Bool { status == .building }

    func startBuild(
        project: Project,
        requestID: UUID,
        settings: AppSettings,
        history: BuildHistoryStore,
        projectStore: ProjectStore
    ) {
        guard !isBuilding else { return }
        AppPaths.ensureDirectories()

        self.history = history
        self.projectStore = projectStore
        self.currentProject = project
        self.currentSettings = settings
        self.currentRequestID = requestID
        self.isCancelling = false
        self.completedRecord = nil
        self.didCompile = false
        self.selectedApp = nil
        self.selectedBundleIcon = project.customIconURL
        self.selectedAppearanceKey = nil

        status = .building
        currentProjectName = project.name
        lastError = nil
        logLines = ["▸ \(buildCommandSummary(for: project))"]
        buildStartedAt = .now
        elapsedSeconds = 0

        let recentDurations = history.builds
            .filter { $0.projectId == project.id && $0.status == .success }
            .prefix(5)
            .map(\.durationSeconds)
        expectedDuration = BuildProgressEstimator.expectedDuration(from: Array(recentDurations))
            ?? BuildProgressEstimator.defaultExpectedDuration
        estimatedProgress = BuildProgressEstimator.progress(elapsed: 0, expected: expectedDuration)
        startProgressTicker()

        let hasIconSource = project.appIconSourceOverride != nil || project.appIconSourceOverrides?.isEmpty == false
        let hasTargetDisplayName = project.targetDisplayNames?.isEmpty == false
        let hasTargetIcon = project.targetBundleIcons?.isEmpty == false
        let resolvesTarget = !project.isSwiftPackage
            && (project.workflowID != nil || hasIconSource || hasTargetDisplayName || hasTargetIcon)
        consumerTask = Task { [weak self] in
            guard let self else { return }
            do {
                var candidate = project
                if resolvesTarget {
                    candidate.appIconSourceOverride = nil
                    let apps = try await XcodeBuildService.resolvedTargets(for: candidate).filter(\.isApplication)
                    let app: ResolvedTarget?
                    if project.workflowID != nil, let id = project.selectedTargetID {
                        app = apps.first { $0.id == id }
                    } else {
                        app = apps.count == 1 ? apps.first : nil
                    }
                    if project.workflowID != nil, app?.builtAppURL == nil {
                        throw BuildError.generic("Choose the application target produced by this scheme and configuration.")
                    }
                    if project.workflowID != nil, let app, app.configuration != project.configurationName {
                        throw BuildError.generic("The application target’s resolved configuration does not match the build request.")
                    }
                    if project.workflowID != nil, let app, app.platform != project.platform {
                        throw BuildError.generic("The application target’s resolved platform does not match the selected build destination.")
                    }
                    candidate.appIconSourceOverride = try XcodeBuildService.iconSourceOverride(
                        for: app, applicationCount: apps.count, project: project
                    )
                    self.selectedBundleIcon = candidate.appIconSourceOverride == nil ? project.bundleIconURL(for: app) : nil
                    self.selectedAppearanceKey = app?.appearanceKey
                    candidate.displayNameOverride = project.appDisplayNameOverride(for: app)
                    if candidate.isMac {
                        _ = try BuildBrandingService.macBundleFilename(for: candidate.displayNameOverride)
                    }
                    self.selectedApp = app?.builtAppURL
                }
                let checkout = try? await GitService.releaseCheckout(for: project)
                try Task.checkCancellation()
                self.currentProject = candidate
                self.launch(candidate, checkout: checkout)
            } catch {
                self.consumerTask = nil
                self.stopProgressTicker()
                self.status = self.isCancelling ? .cancelled : .failed
                self.lastError = self.isCancelling ? nil : error.localizedDescription
                self.logLines.append(self.isCancelling ? "▸ Build cancelled." : error.localizedDescription)
                self.recordIncompleteBuild(project: project, status: self.status)
                self.onCompletion?(self.status, nil, self.lastError)
            }
        }
    }

    private func launch(_ project: Project, checkout: GitService.ReleaseCheckout?) {
        let channel = EagerLineChannel()
        let box = ExitCodeBox()

        let invocation = Self.buildInvocation(for: project)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: invocation.executable)
        proc.arguments = invocation.arguments
        proc.currentDirectoryURL = invocation.cwd

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        let handle = pipe.fileHandleForReading

        do {
            try proc.run()
            process = proc
            onPhaseChanged?(.compiling)
        } catch {
            lastError = error.localizedDescription
            logLines.append("▸ ERROR: \(error.localizedDescription)")
            status = .failed
            channel.finish()
            stopProgressTicker()
            recordIncompleteBuild(project: project, status: status)
            onCompletion?(.failed, nil, lastError)
            return
        }

        try? pipe.fileHandleForWriting.close()
        Task.detached(priority: .userInitiated) {
            let lineBuffer = LineBuffer()
            while true {
                let data = handle.availableData
                guard !data.isEmpty else { break }
                for line in lineBuffer.append(data) { channel.yield(line) }
            }
            if let finalLine = lineBuffer.flush() { channel.yield(finalLine) }
            try? handle.close()
            proc.waitUntilExit()
            box.set(proc.terminationStatus)
            channel.finish()
        }
        consumerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for await line in channel.stream {
                self.logLines.append(line)
            }
            self.process = nil
            await self.finalize(exitCode: box.value, checkout: checkout)
        }
    }

    func cancel() {
        guard isBuilding else { return }
        isCancelling = true
        if let process {
            if process.isRunning { process.terminate() }
        } else { consumerTask?.cancel() }
    }

    func reset() {
        guard !isBuilding else { return }
        status = .idle
        lastError = nil
        currentProjectName = nil
        currentRequestID = nil
        logLines.removeAll()
        buildStartedAt = nil
        elapsedSeconds = 0
        estimatedProgress = nil
    }

    /// The command, arguments, and working directory used to build a project —
    /// `xcodebuild` for Xcode projects/workspaces, `swift build` for packages.
    static func buildInvocation(for project: Project) -> (executable: String, arguments: [String], cwd: URL) {
        if project.kind == .swiftPackage {
            return (SwiftPackageService.swiftPath,
                    SwiftPackageService.buildArguments(product: project.selectedScheme, configuration: project.configuration),
                    project.workingDirectory)
        }
        return (XcodeBuildService.xcodebuildPath,
                XcodeBuildService.buildArguments(for: project),
                project.workingDirectory)
    }

    private func buildCommandSummary(for project: Project) -> String {
        let invocation = Self.buildInvocation(for: project)
        return (invocation.executable as NSString).lastPathComponent + " " + invocation.arguments.joined(separator: " ")
    }

    /// Ticks elapsed time + the derived progress estimate every half second
    /// while a build is running.
    private func startProgressTicker() {
        progressTicker?.cancel()
        progressTicker = Task { [weak self] in
            while let self, !Task.isCancelled, self.isBuilding {
                if let startedAt = self.buildStartedAt {
                    let elapsed = Date().timeIntervalSince(startedAt)
                    self.elapsedSeconds = elapsed
                    self.estimatedProgress = BuildProgressEstimator.progress(elapsed: elapsed, expected: self.expectedDuration)
                    self.reportPercent(self.estimatedProgress.map { Int($0 * 100) })
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func stopProgressTicker() {
        progressTicker?.cancel()
        progressTicker = nil
        reportPercent(nil)
    }

    private func reportPercent(_ percent: Int?) {
        guard percent != lastReportedPercent else { return }
        lastReportedPercent = percent
        onProgressPercent?(percent)
    }

    private func finalize(exitCode: Int32, checkout: GitService.ReleaseCheckout?) async {
        let startedAt = buildStartedAt ?? .now
        let duration = Date().timeIntervalSince(startedAt)
        stopProgressTicker()
        estimatedProgress = 1
        defer {
            process = nil
            consumerTask = nil
            onCompletion?(status, completedRecord, lastError)
        }

        guard let project = currentProject, let settings = currentSettings else {
            status = .idle
            return
        }

        if isCancelling {
            status = .cancelled
            logLines.append("▸ Build cancelled.")
            recordIncompleteBuild(project: project, status: status)
            return
        }

        if exitCode != 0 {
            let command = URL(fileURLWithPath: Self.buildInvocation(for: project).executable).lastPathComponent
            let err = BuildError.processFailed(command: command, exitCode: exitCode)
            lastError = err.localizedDescription
            logLines.append("▸ \(err.localizedDescription)")
            status = .failed
            recordIncompleteBuild(project: project, status: status)
            notifyIfEnabled(settings: settings, projectName: project.name, success: false, detail: err.localizedDescription)
            return
        }

        didCompile = true
        onPhaseChanged?(.packaging)
        let compiledCheckout: GitService.ReleaseCheckout?
        if let checkout, (try? await GitService.releaseCheckout(for: project)) == checkout {
            compiledCheckout = checkout
        } else {
            compiledCheckout = nil
        }
        do {
            try Task.checkCancellation()
            var appURL: URL
            if project.isSwiftPackage {
                appURL = try await locatePackageApp(project: project)
                logLines.append("▸ Wrapped executable into app bundle: \(appURL.path)")
            } else {
                if let selectedApp { appURL = selectedApp }
                else { appURL = try XcodeBuildService.locateApp(for: project) }
            }
            logLines.append("▸ Found app: \(appURL.path)")
            if let source = project.appIconSourceOverride, !project.isSwiftPackage,
               BuildBrandingService.compiledIconName(in: appURL, isMac: project.isMac) != source {
                throw BuildError.packagingFailed("Xcode did not compile the selected app icon. Add the resource to this application target and try again.")
            }


            // Bake the project's custom icon/name into the bundle before
            // anything reads or packages it, so the installed app carries them.
            if selectedBundleIcon != nil || project.displayNameOverride?.isEmpty == false
                || project.marketingVersionOverride != nil || project.buildNumberOverride != nil {
                let staging = AppPaths.supportURL.appendingPathComponent("Branded Products", isDirectory: true)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                let fileName = project.isMac
                    ? try BuildBrandingService.macBundleFilename(for: project.displayNameOverride) ?? appURL.lastPathComponent
                    : appURL.lastPathComponent
                let copy = staging.appendingPathComponent(fileName)
                try FileManager.default.copyItem(at: appURL, to: copy)
                appURL = copy
            }
            let brandingLog = try await BuildBrandingService.apply(
                iconURL: selectedBundleIcon,
                displayName: project.displayNameOverride,
                to: appURL,
                isMac: project.isMac,
                marketingVersion: project.marketingVersionOverride,
                buildNumber: project.buildNumberOverride
            )
            logLines.append(contentsOf: brandingLog)
            try Task.checkCancellation()

            let info = try XcodeBuildService.readAppInfo(at: appURL)
            let appName = appURL.deletingPathExtension().lastPathComponent

            // Verify the code signature before packaging so nobody discovers a
            // broken artifact at install time. Unsigned is only a warning; the
            // guidance differs by platform.
            if case .genericIOSSimulator = project.destination {
                logLines.append("▸ Simulator build — skipping signature check (not installable on device).")
            } else if let authority = await XcodeBuildService.codesignAuthority(at: appURL) {
                logLines.append("▸ Code signature: \(authority)")
            } else if project.isMac {
                logLines.append("▸ ⚠️ App is NOT code-signed. Gatekeeper will block it on other Macs until it's signed/notarized, or opened via System Settings → Privacy & Security. To sign: open the project in Xcode → Signing & Capabilities → set a Team.")
            } else {
                logLines.append("▸ ⚠️ App is NOT code-signed. SideStore/AltStore will re-sign it, but direct device install will fail. To sign: open the project in Xcode → Signing & Capabilities → set a Team.")
            }
            try Task.checkCancellation()

            let outputURL: URL
            if project.isMac {
                let format = project.resolvedExportFormat
                logLines.append("▸ Packaging \(format.displayName)…")
                outputURL = try await MacPackager.export(
                    format: format,
                    appURL: appURL,
                    appName: appName,
                    version: info.version,
                    buildNumber: info.buildNumber,
                    outputFolder: settings.outputURL,
                    keepLatest: settings.keepLatestIPA
                )
            } else {
                logLines.append("▸ Packaging IPA…")
                outputURL = try await IPAPackager.pack(
                    appURL: appURL,
                    appName: appName,
                    version: info.version,
                    buildNumber: info.buildNumber,
                    outputFolder: settings.outputURL,
                    keepLatest: settings.keepLatestIPA
                )
            }

            let size = IPAPackager.fileSize(at: outputURL)
            logLines.append("▸ Ready: \(outputURL.path) (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))")

            let releaseArtifact: BuildRecord.ReleaseArtifact?
            if let compiledCheckout, let digest = try? await DistributionService.sha256(outputURL) {
                releaseArtifact = BuildRecord.ReleaseArtifact(checkout: compiledCheckout, sha256: digest)
            } else {
                releaseArtifact = nil
            }
            let record = BuildRecord(
                projectId: project.id,
                projectName: project.name,
                scheme: project.selectedScheme ?? "",
                configuration: project.configurationName,
                version: info.version,
                buildNumber: info.buildNumber,
                date: .now,
                sizeBytes: size,
                status: .success,
                outputURL: outputURL,
                appPath: appURL.path,
                durationSeconds: duration,
                log: logLines.joined(separator: "\n"),
                requestID: currentRequestID,
                appearanceKey: selectedAppearanceKey,
                releaseArtifact: releaseArtifact
            )
            completedRecord = record
            history?.add(record)
            if settings.autoCleanOldBuilds {
                history?.prune(to: settings.keepBuildHistoryCount)
                AutoClean.run(settings: settings, projectName: project.name)
            }
            projectStore?.markBuilt(projectId: project.id)
            if isCancelling || Task.isCancelled {
                status = .cancelled
                logLines.append("▸ Packaging completed before cancellation. The package is available.")
                return
            }
            status = .success
            notifyIfEnabled(
                settings: settings,
                projectName: project.name,
                success: true,
                detail: "\(info.version) (\(info.buildNumber)) • \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))"
            )
        } catch {
            if isCancelling || Task.isCancelled || error is CancellationError {
                status = .cancelled
                logLines.append("▸ Packaging cancelled.")
                recordIncompleteBuild(project: project, status: status)
                return
            }
            lastError = error.localizedDescription
            logLines.append("▸ ERROR: \(error.localizedDescription)")
            status = .failed
            recordIncompleteBuild(project: project, status: status)
            notifyIfEnabled(settings: settings, projectName: project.name, success: false, detail: error.localizedDescription)
        }
    }

    /// Locates the executable produced by `swift build` and wraps it in a
    /// minimal `.app` so the rest of the pipeline (signing check, packaging)
    /// can treat it like any other Mac app.
    private func locatePackageApp(project: Project) async throws -> URL {
        let binPath = try await SwiftPackageService.binPath(
            packageDir: project.workingDirectory,
            configuration: project.configuration
        )
        let product = project.selectedScheme ?? project.name
        let executable = binPath.appendingPathComponent(product)
        guard FileManager.default.fileExists(atPath: executable.path) else {
            throw BuildError.packagingFailed("Built executable '\(product)' not found at \(executable.path). Pick the correct product in Settings.")
        }
        let container = project.workingDirectory.appendingPathComponent(".build/packaged", isDirectory: true)
        try? FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let bundleId = "com.iosbuildmanager." + product.lowercased().replacingOccurrences(of: " ", with: "-")
        return try SwiftPackageService.wrapExecutableInApp(
            executableURL: executable,
            appName: product,
            bundleIdentifier: bundleId,
            version: project.marketingVersionOverride ?? "1.0",
            buildNumber: project.buildNumberOverride ?? "1",
            containerDir: container
        )
    }

    private func notifyIfEnabled(settings: AppSettings, projectName: String, success: Bool, detail: String) {
        guard settings.notifyOnBuildComplete else { return }
        NotificationService.buildFinished(projectName: projectName, success: success, detail: detail)
    }

    private func recordIncompleteBuild(project: Project, status: BuildStatus) {
        let record = BuildRecord(
            projectId: project.id,
            projectName: project.name,
            scheme: project.selectedScheme ?? "",
            configuration: project.configurationName,
            version: "—",
            buildNumber: "—",
            date: .now,
            sizeBytes: 0,
            status: status,
            outputURL: settingsFailureURL(project: project),
            appPath: nil,
            durationSeconds: Date().timeIntervalSince(buildStartedAt ?? .now),
            log: logLines.joined(separator: "\n"),
            requestID: currentRequestID
        )
        history?.add(record)
        if let settings = currentSettings, settings.autoCleanOldBuilds {
            history?.prune(to: settings.keepBuildHistoryCount)
        }
    }

    private func settingsFailureURL(project: Project) -> URL {
        (currentSettings?.outputURL ?? AppPaths.defaultOutputURL)
            .appendingPathComponent("\(project.name)-failed.ipa")
    }
}
