import AppKit
import SwiftUI

private enum DistributionPage: String, CaseIterable, Identifiable {
    case setup = "Build Setup"
    case appearance = "App Appearance"
    case destinations = "Destinations"
    case requests = "Build Requests"
    case repository = "Repository"

    var id: Self { self }
    var systemImage: String {
        switch self {
        case .setup: return "slider.horizontal.3"
        case .appearance: return "app.dashed"
        case .destinations: return "shippingbox"
        case .requests: return "clock.arrow.circlepath"
        case .repository: return "point.3.connected.trianglepath.dotted"
        }
    }

    var usesBuildView: Bool { self == .setup || self == .destinations || self == .requests }
}

struct DistributionWorkspace: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var projects: ProjectStore
    @EnvironmentObject private var github: GitHubStore
    @State private var page: DistributionPage = .setup
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("Project", selection: $model.selectedProjectId) {
                    Text("Select a Project").tag(nil as UUID?)
                    ForEach(projects.projects) { project in
                        Text(project.name).tag(Optional(project.id))
                    }
                }
                .frame(maxWidth: 360)
                .disabled(github.isWorking)
                Button {
                    let panel = NSOpenPanel()
                    panel.title = "Choose an Xcode Project, Workspace or Swift Package"
                    panel.canChooseDirectories = true
                    if panel.runModal() == .OK, let url = panel.url {
                        error = model.addProject(from: url) == nil ? "No supported project was found at the selected location." : nil
                    }
                } label: {
                    Label("Browse…", systemImage: "folder")
                }
                .disabled(github.isWorking)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)

            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red).padding(10)
            }

            Divider()
            HSplitView {
                List(DistributionPage.allCases, selection: Binding(
                    get: { Optional(page) }, set: { if let value = $0 { page = value } }
                )) { item in
                    Label(item.rawValue, systemImage: item.systemImage)
                        .padding(.vertical, 5)
                        .tag(item)
                }
                .listStyle(.inset)
                .disabled(github.isWorking)
                .frame(minWidth: 148, idealWidth: 174, maxWidth: 220)

                VStack(spacing: 0) {
                    if let project = model.selectedProject {
                        let draft = Binding(get: { model.distributionDraft(for: project) },
                                            set: { model.updateDistributionDraft($0, projectID: project.id) })
                        DistributionProjectWorkflow(project: project, page: $page, draft: draft).id(project.id)
                    } else if page == .repository {
                        GitHubView()
                    } else {
                        VStack(spacing: 14) {
                            EmptyStateView(title: "Example App", systemImage: "app.dashed",
                                           description: Text("Select a registered project, browse for one, or clone a repository."))
                            Button("Choose a Repository") { page = .repository }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("GitHub & Distribution")
    }
}

private struct DistributionProjectWorkflow: View {
    let project: Project
    @Binding var page: DistributionPage
    @Binding var draft: DistributionDraft
    @State private var target: ResolvedTarget?
    @State private var projectRefresh = 0
    @State private var previousPage: DistributionPage?

    var body: some View {
        ZStack {
            DistributionBuildView(project: project, projectRefresh: projectRefresh,
                                  page: $page, selectedTarget: $target, draft: $draft)
                .opacity(page.usesBuildView ? 1 : 0)
                .disabled(!page.usesBuildView)
                .allowsHitTesting(page.usesBuildView)
                .accessibilityHidden(!page.usesBuildView)
            if page == .appearance {
                AppearanceView(target: target, openBuildSetup: { page = .setup })
            } else if page == .repository {
                GitHubView()
            }
        }
        .onAppear { previousPage = page }
        .onChange(of: page) { next in
            if previousPage == .repository { projectRefresh += 1 }
            previousPage = next
        }
    }
}

private struct DistributionBuildView: View {
    @EnvironmentObject private var history: BuildHistoryStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var devices: DeviceStore
    @EnvironmentObject private var github: GitHubStore
    @EnvironmentObject private var projects: ProjectStore
    let project: Project
    let projectRefresh: Int
    @Binding var page: DistributionPage
    @Binding var selectedTarget: ResolvedTarget?
    @Binding var draft: DistributionDraft

    @State private var items: XcodeBuildService.ProjectItems?
    @State private var targets: [ResolvedTarget] = []
    @State private var workspaceConfigurations: (scheme: String, names: [String])?
    @State private var pendingRequest: BuildRequest?
    @State private var loading = false
    @State private var loadingItems = false
    @State private var metadataRevision = 0
    @State private var preparationTask: Task<Void, Never>?
    @State private var error: String?
    @State private var settingsError: String?
    @State private var confirmResume = false
    @State private var pendingRetry: BuildRequest?
    @State private var checkingICloud = false

    private var selectionKey: String {
        [draft.scheme, draft.configuration, draft.destination.id, String(metadataRevision)].joined(separator: "|")
    }
    private var applications: [ResolvedTarget] { targets.filter { $0.isApplication && $0.configuration == draft.configuration } }
    private var target: ResolvedTarget? { applications.first { $0.id == draft.targetID } }
    private var platform: ProjectPlatform { project.isSwiftPackage ? .macOS : target?.platform ?? .unknown }
    private var availableFormats: [ExportFormat] { ExportFormat.formats(for: platform) }
    private var requests: [QueuedBuild] { model.buildQueue.state.distributionRequests(for: project.id) }
    private var selectedRequest: Binding<UUID?> {
        Binding(get: { model.selectedDistributionRequest(for: project.id) },
                set: { model.selectDistributionRequest($0, for: project.id) })
    }

    var body: some View {
        Group {
            if page == .requests, requests.isEmpty {
                EmptyStateView(title: "No Build Requests", systemImage: "clock.arrow.circlepath",
                               description: Text("Queued builds and delivery results will appear here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                workflowForm
            }
        }
        .safeAreaInset(edge: .bottom) { buildActions }
        .task(id: projectRefresh) {
            await loadItems()
        }
        .onDisappear { preparationTask?.cancel() }
        .onChange(of: page) { next in
            if next != .setup && next != .destinations { preparationTask?.cancel() }
        }
        .task(id: selectionKey) { await loadTargets() }
        .onChange(of: target) { selectedTarget = $0 }
        .onChange(of: platform) { newPlatform in
            if let format = draft.format, !ExportFormat.formats(for: newPlatform).contains(format), newPlatform != .unknown {
                draft.format = nil
            }
        }
        .confirmationDialog("Resume the interrupted queue?", isPresented: $confirmResume) {
            Button("Resume Queue") {
                do {
                    try model.resumeBuildQueue()
                    error = nil
                } catch { self.error = error.localizedDescription }
            }
        } message: {
            Text("Check that the previous build and delivery processes have stopped before resuming.")
        }
        .confirmationDialog("Distribute the existing package again?", isPresented: Binding(
            get: { pendingRetry != nil }, set: { if !$0 { pendingRetry = nil } }
        ), titleVisibility: .visible, presenting: pendingRetry) { request in
            Button("Retry Delivery") { submitRetry(request) }
        } message: { request in
            if let plan = request.distribution, plan.destinations.contains(.github) {
                let release = "\(plan.repository ?? "") at tag \(plan.releaseTag ?? "")"
                Text(plan.useExistingRelease
                     ? "Retry uploading the existing package to the release on \(release)."
                     : "Retry uploading the existing package and publishing the release on \(release).")
            } else if let plan = request.distribution, plan.destinations.contains(.device) {
                Text(plan.deviceInstallPolicy == .allowUpdate
                     ? "Send the saved app to the original device. An existing installation of this app may be updated."
                     : "Send the saved app to the original device for a first installation only.")
            } else {
                let folder = request.distribution?.folders[.iCloud] ?? "iCloud Drive / iOS Builds"
                Text("Copy the package to \(folder). macOS may sync the copy to iCloud.")
            }
        }
        .confirmationDialog("Build and distribute this application?", isPresented: Binding(
            get: { pendingRequest != nil }, set: { if !$0 { pendingRequest = nil } }
        ), titleVisibility: .visible, presenting: pendingRequest) { request in
            Button("Build and Distribute") { submit(request) }
        } message: { request in
            let destinations = request.distribution?.destinations.map(\.title).joined(separator: ", ") ?? ""
            if let plan = request.distribution, plan.destinations.contains(.device) {
                Text(destinations + (plan.deviceInstallPolicy == .allowUpdate
                    ? ". An existing installation on the selected device may be updated."
                    : ". Device delivery allows a first installation only."))
            } else {
                Text(destinations)
            }
        }
    }

    private var workflowForm: some View {
        Form {
            if page == .requests, let job = requests.first(where: { $0.id == selectedRequest.wrappedValue }) ?? requests.first {
                Section("Build Requests") {
                    Picker("Request", selection: selectedRequest) {
                        Text("Latest Request").tag(nil as UUID?)
                        ForEach(requests) { request in
                            let scheme = request.project?.selectedScheme ?? request.request.scheme ?? project.name
                            Text("\(scheme) · \(request.createdAt.formatted(date: .abbreviated, time: .standard))")
                                .tag(Optional(request.id))
                        }
                    }
                    jobControls(job)
                }
            }
            if page == .setup {
                Section("Build Configuration") {
                    Picker("Scheme or Product", selection: $draft.scheme) {
                        Text("Select…").tag("")
                        ForEach(items?.schemes ?? [], id: \.self) { Text($0).tag($0) }
                    }
                    Picker("Configuration", selection: $draft.configuration) {
                        ForEach(configurations, id: \.self) { Text($0).tag($0) }
                    }
                    if project.isWorkspace, (items?.configurations ?? []).isEmpty {
                        TextField("Custom Workspace Configuration", text: $draft.workspaceConfiguration)
                            .onSubmit {
                                let value = draft.workspaceConfiguration.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !value.isEmpty { draft.configuration = value }
                                draft.workspaceConfiguration = ""
                            }
                    }
                    Picker("Build Destination", selection: Binding(get: { draft.destination }, set: { destination in
                        draft.destination = destination
                        draft.detectsDefaultDestination = false
                    })) {
                        Text("My Mac").tag(BuildDestination.macOS)
                        if !project.isSwiftPackage {
                            ForEach(devices.allDestinations) { Text($0.displayName).tag($0) }
                        }
                    }
                    if !project.isSwiftPackage {
                        Picker("Application Target", selection: $draft.targetID) {
                            Text("Select…").tag("")
                            ForEach(applications) { Text($0.target).tag($0.id) }
                        }
                    }
                    if let target {
                        LabeledContent("Display Name", value: target.preferredDisplayName)
                        if let localized = target.localizedName, localized.value != target.displayName {
                            LabeledContent("Base Display Name", value: target.displayName)
                        }
                        LabeledContent("Bundle Identifier", value: target.bundleIdentifier)
                        LabeledContent("Platform", value: target.platform.rawValue)
                        LabeledContent("App Icon Source", value: target.iconName.isEmpty ? "Unspecified" : target.iconName)
                    }
                    if loading || loadingItems { ProgressView("Resolving build settings…").controlSize(.small) }
                    if let settingsError { Text(settingsError).foregroundStyle(.red) }
                }

                Section("Version & Format") {
                    TextField("Marketing Version", text: $draft.marketingVersion, prompt: Text(target?.marketingVersion ?? "1.0"))
                    TextField("Build Number", text: $draft.buildNumber, prompt: Text(target?.buildNumber ?? "1"))
                    Picker("Export Format", selection: $draft.format) {
                        let defaultFormat = platform == .unknown ? nil : availableFormats.first
                        Text(defaultFormat.map { "Default (\($0.displayName))" } ?? "Platform Default").tag(nil as ExportFormat?)
                        ForEach(availableFormats) { Text($0.displayName).tag(Optional($0)) }
                    }
                }
            }
            if page == .destinations {
                Section("Distribution Destinations") {
                    ForEach(DistributionDestination.allCases) { item in
                        Toggle(isOn: Binding(get: { draft.enabled.contains(item) }, set: {
                            if $0 { draft.enabled.insert(item) } else { draft.enabled.remove(item) }
                        })) {
                            Label(item.title, systemImage: destinationSymbol(item))
                        }
                        .toggleStyle(.checkbox)
                        if draft.enabled.contains(item) { destinationControls(item) }
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            if let queueError = model.buildQueue.lastError { Text(queueError).foregroundStyle(.red) }
            }
        .formStyle(.grouped)
    }

    private var buildActions: some View {
        HStack {
            if page == .requests {
                Button("View Logs") { model.selection = .logs }
                Spacer()
            } else {
                Button(page == .setup ? "Choose Destinations" : "Build Setup") {
                    page = page == .setup ? .destinations : .setup
                }
                Spacer()
                if preparationTask != nil { ProgressView().controlSize(.small) }
                Button("Build") { preparationTask = Task { await prepareBuild() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(preparationTask != nil || loading || loadingItems || items == nil
                              || draft.scheme.isEmpty || platform == .unknown || draft.enabled.isEmpty
                              || model.projectIsQueued(project) || github.isWorking)
            }
        }
        .padding(14)
        .background(.bar)
    }

    private func destinationSymbol(_ destination: DistributionDestination) -> String {
        switch destination {
        case .local: return "folder"
        case .iCloud: return "icloud"
        case .external: return "externaldrive"
        case .network: return "network"
        case .github: return "tag"
        case .device: return "iphone"
        }
    }

    private var configurations: [String] {
        let values = items?.configurations ?? BuildConfiguration.allCases.map(\.rawValue)
        let discovered = workspaceConfigurations.flatMap { $0.scheme == draft.scheme ? $0.names : nil } ?? []
        return Array(Set(values + discovered + [draft.configuration])).sorted()
    }

    @ViewBuilder
    private func destinationControls(_ item: DistributionDestination) -> some View {
        if item.usesFolder || item == .iCloud {
            LabeledContent {
                Button("Choose Folder…") {
                    if let url = chooseFolder(for: item, previous: draft.folders[item]) { draft.folders[item] = url.path }
                }
            } label: {
                Text(draft.folders[item] ?? (item == .iCloud ? "iCloud Drive / iOS Builds" : "Choose a writable folder"))
                    .lineLimit(1).truncationMode(.middle)
            }
            if item == .iCloud, draft.folders[item] != nil {
                Button("Use Default iCloud Folder") { draft.folders[item] = nil }
            }
        } else if item == .github {
            Toggle("Upload to an Existing Release", isOn: $draft.useExistingRelease)
            TextField("Git Tag", text: $draft.tag)
            if !draft.useExistingRelease {
                TextField("Release Title", text: $draft.releaseTitle)
                TextField("Release Notes", text: $draft.notes, axis: .vertical)
            }
        } else if item == .device {
            Picker("Install On", selection: $draft.deviceID) {
                Text("Select a Device").tag("")
                ForEach(devices.devices) { device in
                    if case .connectedDevice(let id, let name) = device { Text(name).tag(id) }
                }
            }
            Picker("Installation", selection: $draft.deviceInstallPolicy) {
                Text("First Installation Only").tag(DeviceInstallPolicy.firstInstallOnly)
                Text("Allow Updating an Existing App").tag(DeviceInstallPolicy.allowUpdate)
            }
            Button("Refresh Devices") { Task { await devices.refresh() } }
            if let error = devices.lastError { Text(error).foregroundStyle(.red) }
        }
    }

    private func chooseFolder(for item: DistributionDestination, previous: String?) -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Choose a " + item.title + " Folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if let previous { panel.directoryURL = URL(fileURLWithPath: previous, isDirectory: true) }
        else if item == .iCloud { panel.directoryURL = AppPaths.defaultOutputURL.deletingLastPathComponent() }
        return panel.runModal() == .OK ? panel.url : nil
    }

    @ViewBuilder
    private func jobControls(_ job: QueuedBuild) -> some View {
        LabeledContent("Queue", value: job.state.capitalized)
        if let build = job.buildPhase { LabeledContent("Build", value: build.capitalized) }
        if let package = job.packagePhase { LabeledContent("Package", value: package.capitalized) }
        if job.buildPhase == "running", model.activeWorkflowID == job.id, let percent = model.buildPercent {
            ProgressView(value: Double(percent), total: 100) {
                Text("Estimated Build Progress")
            } currentValueLabel: {
                Text("\(percent)%").monospacedDigit()
            }
        } else if job.buildPhase == "preparing" || job.packagePhase == "running" {
            ProgressView(job.packagePhase == "running" ? "Packaging…" : "Preparing Build…")
                .controlSize(.small)
        }
        if let build = history.builds.first(where: { $0.requestID == job.id }), build.log?.isEmpty == false {
            Button("View Build Log") { model.inspectedBuildLog = build }
        }
        if let path = job.artifactPath {
            Button("Show Packaged Artifact") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
            }
        }
        ForEach(job.request.distribution?.destinations ?? []) { item in
            let (current, receipt) = model.buildQueue.state.delivery(for: job, destination: item)
            let isRetry = current.id != job.id
            let active = ["running", "queued"].contains(current.state)
            let summary = receipt.map { $0.state.capitalized + " · " + $0.detail }
                ?? (active ? (isRetry ? "Pending Retry" : "Pending")
                    : isRetry ? [current.state.capitalized, current.error].compactMap { $0 }.joined(separator: " · ")
                    : current.state == "cancelled" ? "Cancelled" : "Skipped")
            LabeledContent(item.title) {
                HStack(spacing: 6) {
                    if receipt?.state == "running" { ProgressView().controlSize(.small).accessibilityHidden(true) }
                    Text(summary)
                        .foregroundStyle(receipt?.state == "failed" ? Color.red : Color.secondary)
                        .textSelection(.enabled)
                }
            }
            .accessibilityLabel(Text(item.title))
            .accessibilityValue(Text(summary))
            if item == .iCloud, let receipt, receipt.state == "succeeded" {
                iCloudStatus(for: current, receipt: receipt)
            }
            if isRetry, active {
                Button("Cancel Retry") { cancelRequest(current.id) }
                    .accessibilityLabel(Text("Cancel retry for " + item.title))
            } else if job.retryableDestinations.contains(item), receipt?.state != "succeeded" {
                let title = item == .github ? "Retry GitHub Release…" : item == .device ? "Retry Installation…" : "Retry Copy…"
                Button(title) { prepareRetry(item, job: job) }
                    .accessibilityLabel(Text("Retry delivery to " + item.title))
                    .disabled(model.projectIsQueued(project))
            }
        }
        if let error = job.error { Text(error).foregroundStyle(.red) }
        if ["queued", "running"].contains(job.state) {
            Button("Cancel Request") { cancelRequest(job.id) }
        }
        if model.buildQueue.state.paused {
            Button("Resume Queue…") { confirmResume = true }
        }
    }

    @ViewBuilder
    private func iCloudStatus(for job: QueuedBuild, receipt: DistributionReceipt) -> some View {
        let upload = receipt.iCloudUpload
        let observedJob = page == .requests && (upload?.status.needsRefresh ?? true) ? job.id : nil
        LabeledContent("iCloud Upload", value: upload?.status.label ?? "Unconfirmed")
            .task(id: observedJob) {
                guard observedJob != nil else { return }
                for _ in 0..<12 {
                    do {
                        try await Task.sleep(for: .seconds(5))
                        if checkingICloud { continue }
                        let result = try await model.refreshICloudUpload(for: job, receipt: receipt)
                        if !result.status.needsRefresh { return }
                    } catch { return }
                }
            }
        if let upload {
            if upload.checkedAt != upload.unavailableAt {
                LabeledContent("Last Status Read", value: upload.checkedAt.formatted(date: .abbreviated, time: .shortened))
            }
            if let unavailable = upload.unavailableAt {
                LabeledContent("Check Unavailable", value: unavailable.formatted(date: .abbreviated, time: .shortened))
            }
        }
        Button(checkingICloud ? "Checking iCloud…" : "Refresh iCloud Status") {
            Task {
                checkingICloud = true
                defer { checkingICloud = false }
                do {
                    try await model.refreshICloudUpload(for: job, receipt: receipt)
                    error = nil
                } catch { self.error = error.localizedDescription }
            }
        }
        .disabled(checkingICloud)
    }

    private func prepareRetry(_ item: DistributionDestination, job: QueuedBuild) {
        var plan = DistributionPlan(destinations: [item])
        if item == .github {
            guard let original = job.request.distribution else { return }
            plan = original
            plan.destinations = [.github]
            plan.folders = [:]
            plan.deviceID = nil
            plan.deviceInstallPolicy = nil
        }
        if item == .device {
            plan.deviceID = job.request.distribution?.deviceID
            plan.deviceInstallPolicy = job.request.distribution?.deviceInstallPolicy
        }
        if item.usesFolder {
            guard let url = chooseFolder(for: item, previous: job.request.distribution?.folders[item]) else { return }
            plan.folders[item] = url.path
        } else if item == .iCloud {
            plan.folders[item] = draft.folders[item] ?? job.request.distribution?.folders[item]
        }
        let request = BuildRequest(action: "retry-delivery", projectId: project.id,
                                   targetId: job.id, distribution: plan)
        if item == .iCloud || item == .github || item == .device { pendingRetry = request }
        else { submitRetry(request) }
    }

    private func cancelRequest(_ id: UUID) {
        do {
            try model.cancelBuildRequest(id)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func submitRetry(_ request: BuildRequest) {
        do {
            try model.submitWorkflow(request)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func loadItems() async {
        loadingItems = true
        targets = []
        workspaceConfigurations = nil
        defer {
            if !Task.isCancelled {
                loadingItems = false
                metadataRevision += 1
            }
        }
        do {
            let result = try await XcodeBuildService.projectItems(for: project)
            guard !Task.isCancelled else { return }
            items = result
            let schemes = result.schemes ?? []
            if !schemes.contains(draft.scheme) {
                draft.scheme = (project.selectedScheme.flatMap { schemes.contains($0) ? $0 : nil }) ?? schemes.first ?? ""
            }
            if let names = result.configurations, !names.isEmpty, !names.contains(draft.configuration) {
                draft.configuration = names.contains(project.configurationName) ? project.configurationName : names[0]
            }
            if draft.detectsDefaultDestination, !project.isSwiftPackage {
                var selected = project
                selected.selectedScheme = draft.scheme
                let platform = await XcodeBuildService.detectPlatform(for: selected)
                if !Task.isCancelled, draft.detectsDefaultDestination, draft.scheme == selected.selectedScheme {
                    if platform == .macOS { draft.destination = .macOS }
                    if platform != .unknown { draft.detectsDefaultDestination = false }
                }
            }
        } catch {
            if !Task.isCancelled {
                items = nil
                self.error = error.localizedDescription
            }
        }
    }

    private func loadTargets() async {
        targets = []
        settingsError = nil
        loading = false
        guard !loadingItems, items != nil, !draft.scheme.isEmpty, !project.isSwiftPackage else { return }
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        do {
            var candidate = project
            candidate.selectedScheme = draft.scheme
            candidate.selectedConfiguration = draft.configuration
            candidate.destination = draft.destination
            candidate.appIconSourceOverride = nil
            let result = try await XcodeBuildService.resolvedTargets(for: candidate, includeLocalizedNames: true)
            guard !Task.isCancelled else { return }
            targets = result
            let apps = applications
            draft.targetID = (apps.first { $0.id == draft.targetID } ?? apps.first { $0.id == project.selectedTargetID }
                ?? apps.first)?.id ?? ""
            if apps.isEmpty && result.contains(where: \.isApplication) {
                settingsError = "Xcode did not resolve an application for the selected configuration."
            }
            if project.isWorkspace, workspaceConfigurations?.scheme != candidate.selectedScheme {
                let names = await XcodeBuildService.memberConfigurations(for: result)
                guard !Task.isCancelled, let scheme = candidate.selectedScheme, scheme == draft.scheme else { return }
                workspaceConfigurations = (scheme, names)
            }
        } catch { if !Task.isCancelled { settingsError = error.localizedDescription } }
    }

    private func prepareBuild() async {
        defer { preparationTask = nil }
        error = nil
        let draft = self.draft
        let targetID = target?.id
        let platform = self.platform
        do {
            var plan = DistributionPlan(destinations: DistributionDestination.allCases.filter(draft.enabled.contains),
                                        folders: draft.folders, deviceID: draft.deviceID)
            if draft.enabled.contains(.device) { plan.deviceInstallPolicy = draft.deviceInstallPolicy }
            if draft.enabled.contains(.github) {
                let checkout = try await GitService.releaseCheckout(for: project)
                plan.repository = checkout.repository
                plan.expectedRevision = checkout.revision
                plan.releaseTag = draft.tag
                plan.releaseTitle = draft.releaseTitle.isEmpty ? nil : draft.releaseTitle
                plan.releaseNotes = draft.notes.isEmpty ? nil : draft.notes
                plan.useExistingRelease = draft.useExistingRelease
            }
            try Task.checkCancellation()
            guard model.selectedProjectId == project.id else { return }
            guard self.draft == draft else {
                throw BuildError.generic("The build settings changed while the request was being prepared. Review them and click Build again.")
            }
            if draft.enabled.contains(.device), platform != .iOS || draft.destination == .genericIOSSimulator {
                throw BuildError.generic("Select an iOS device build destination for installation.")
            }
            if let format = draft.format, !ExportFormat.formats(for: platform).contains(format) {
                throw BuildError.generic("Choose an export format supported by the selected build destination.")
            }
            try plan.validateConfiguration()
            let request = BuildRequest(projectId: project.id, scheme: draft.scheme,
                configuration: BuildConfiguration(rawValue: draft.configuration)?.rawValue,
                targetSelection: targetID, configurationName: draft.configuration, destination: draft.destination,
                exportFormat: draft.format,
                marketingVersion: draft.marketingVersion.isEmpty ? nil : draft.marketingVersion,
                buildNumber: draft.buildNumber.isEmpty ? nil : draft.buildNumber,
                distribution: plan)
            if draft.enabled.contains(.github) || draft.enabled.contains(.device) || draft.enabled.contains(.iCloud) {
                pendingRequest = request
            }
            else { submit(request) }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func submit(_ request: BuildRequest) {
        do {
            guard !model.projectIsQueued(project), !github.isWorking else { throw BuildError.generic("An operation is already in progress.") }
            try model.submitWorkflow(request)
            model.selectDistributionRequest(request.id, for: project.id)
            projects.update(project.id) {
                $0.selectedScheme = request.scheme
                $0.selectedTargetID = request.targetSelection
                if let destination = request.destination {
                    $0.destination = destination
                    $0.detectedPlatform = destination.isMac ? .macOS : .iOS
                }
                $0.exportFormat = request.exportFormat
                if let raw = request.configuration, let legacy = BuildConfiguration(rawValue: raw) {
                    $0.configuration = legacy
                    $0.selectedConfiguration = nil
                } else {
                    $0.selectedConfiguration = request.configurationName
                }
            }
            page = .requests
        } catch { self.error = error.localizedDescription }
    }
}
