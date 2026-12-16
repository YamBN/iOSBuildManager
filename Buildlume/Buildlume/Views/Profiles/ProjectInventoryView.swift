import AppKit
import SwiftUI

struct ProjectInventoryView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var projects: ProjectStore
    @EnvironmentObject private var certificates: CertificateStore
    @EnvironmentObject private var profiles: ProvisioningProfileStore
    @State private var showAccounts = false
    @State private var showProfiles = false
    @State private var accountAction = AccountAction.add
    @State private var refreshOnReturn = false
    @State private var teamDetails: String?
    @State private var filter = ""

    private enum AccountAction: String, CaseIterable {
        case add = "Add Account"
        case remove = "Remove Account"

        var instruction: String {
            switch self {
            case .add: return "In Xcode, open Settings → Apple Accounts and click + to sign in."
            case .remove: return "In Xcode, open Settings → Apple Accounts, select the account, and click −."
            }
        }
    }
    @State private var found: [DiscoveredProject] = []
    @State private var selected: String?
    @State private var canonicalRegisteredPaths: Set<String> = []
    @State private var roots: [URL] = []
    @State private var scanTask: Task<Void, Never>?
    @State private var scanGeneration = UUID()
    @State private var scanCancelled = false
    @State private var visited = 0
    @State private var denied = 0
    @State private var showScope = false
    @State private var error: String?
    @State private var accountError: String?
    @State private var notice: String?
    @State private var inspecting = false
    @State private var inspection: Project?
    @State private var metadata: XcodeBuildService.ProjectItems?
    @State private var scheme = ""
    @State private var configuration = "Release"
    @State private var customConfiguration = ""
    @State private var workspaceConfigurations: (scheme: String, names: [String])?
    @State private var destination = BuildDestination.genericIOS
    @State private var targets: [ResolvedTarget] = []
    @State private var selectedTarget: String?
    @State private var team = ""
    @State private var proposed: SigningChange?
    @State private var availableRollback: (target: ResolvedTarget, change: SigningChange)?
    @State private var pendingRollback: SigningChange?
    @State private var modifying = false

    private struct Entry: Identifiable {
        let id: String
        let name: String
        let platform: String
        let location: String
        let registered: Project?
        let found: DiscoveredProject?
    }

    private var inventory: [Entry] {
        let saved = projects.projects.map {
            Entry(id: $0.id.uuidString, name: $0.name, platform: $0.platform == .unknown ? "—" : $0.platform.rawValue,
                  location: ProjectDiscovery.pathKey(for: $0.fileURL), registered: $0, found: nil)
        }
        let existing = canonicalRegisteredPaths.union(saved.map(\.location))
        return saved + found.filter { !existing.contains(ProjectDiscovery.pathKey(for: $0.registrationURL)) }.map {
            Entry(id: $0.id, name: $0.name, platform: $0.kind == .swiftPackage ? "macOS" : "—",
                  location: $0.id, registered: nil, found: $0)
        }
    }

    private var entry: Entry? { inventory.first { $0.id == selected } }
    private var target: ResolvedTarget? { targets.first { $0.id == selectedTarget } }
    private var configurations: [String] {
        let values = metadata?.configurations ?? BuildConfiguration.allCases.map(\.rawValue)
        let discovered = workspaceConfigurations.flatMap { $0.scheme == scheme ? $0.names : nil } ?? []
        return Array(Set(values + discovered + [configuration])).sorted()
    }
    private var teamIDs: [String] {
        Set(profiles.profiles.map(\.teamId) + certificates.identities.compactMap(\.teamId))
            .filter { $0.range(of: #"^[A-Z0-9]{10}$"#, options: .regularExpression) != nil }.sorted()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label("Project Signing", systemImage: "signature").font(.headline)
                Spacer()
                Button { showAccounts = true } label: {
                    Label("Signing Teams", systemImage: "person.2")
                }
                Button { showProfiles = true } label: {
                    Label("Profiles", systemImage: "doc.badge.gearshape")
                }
                Menu {
                    Button("Scan Locations…") { showScope = true }.disabled(scanTask != nil)
                    Button("Refresh Signing Assets") { Task { await model.refreshSigning() } }
                    Button("Manage Certificates") { model.selection = .certificates }
                } label: {
                    Label("More Signing Actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .fixedSize()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
            Divider()
            projectTable
        }
        .navigationTitle("Profiles & Projects")
        .sheet(isPresented: $showAccounts) { teams }
        .sheet(isPresented: $showProfiles) {
            VStack(spacing: 0) {
                ProfilesView()
                Divider()
                HStack { Spacer(); Button("Done") { showProfiles = false }.keyboardShortcut(.defaultAction) }
                    .padding(14)
            }
            .frame(minWidth: 530, idealWidth: 620, minHeight: 380)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard refreshOnReturn else { return }
            refreshOnReturn = false
            Task { await model.refreshSigning() }
        }
        .task { await model.refreshSigning() }
        .task(id: projects.projects.map(\.path)) {
            canonicalRegisteredPaths = []
            let urls = projects.projects.map(\.fileURL)
            let resolver = Task.detached(priority: .utility) {
                Set(urls.lazy.prefix(while: { _ in !Task.isCancelled }).map {
                    ProjectDiscovery.pathKey(for: $0.resolvingSymlinksInPath())
                })
            }
            let locations = await withTaskCancellationHandler { await resolver.value } onCancel: { resolver.cancel() }
            if !Task.isCancelled { canonicalRegisteredPaths = locations }
        }
        .onDisappear { stopScan() }
        .task(id: entry?.id) {
            inspection = nil
            metadata = nil
            clearTargets()
            error = nil
            notice = nil
            inspecting = false
            guard let entry else { return }
            await inspect(entry)
            if !Task.isCancelled, let inspection, !scheme.isEmpty, !inspection.isSwiftPackage {
                await resolve(inspection)
            }
        }
        .confirmationDialog("Authorize Project Discovery", isPresented: $showScope, titleVisibility: .visible) {
            Button("Choose Scan Locations…") { chooseRoots() }
        } message: {
            Text("Buildlume lists Xcode projects, workspaces, and Swift packages inside the folders or mounted volumes you select. System and dependency folders are skipped. Projects are registered only when you choose Add Project.")
        }
        .confirmationDialog("Restore the Previous Signing Team?", isPresented: Binding(
            get: { pendingRollback != nil },
            set: { if !$0 { pendingRollback = nil } }
        ), titleVisibility: .visible, presenting: pendingRollback) { change in
            Button("Restore Team") { Task { await rollback(change) } }
        } message: { change in
            let team = change.previousTeam.isEmpty ? "Unassigned" : change.previousTeam
            Text("Restore \(team) for \(change.target) in the \(change.configuration) configuration.")
        }
        .sheet(item: $proposed) { change in
            VStack(alignment: .leading, spacing: 16) {
                Text("Change Signing Team").font(.title2.bold())
                LabeledContent("Target", value: change.target)
                LabeledContent("Configuration", value: change.configuration)
                LabeledContent("Verify Using", value: destination.displayName)
                if let key = change.settingKey {
                    LabeledContent("Xcode Setting", value: key)
                }
                LabeledContent("Current Team", value: change.previousTeam.isEmpty ? "Unassigned" : change.previousTeam)
                LabeledContent("Proposed Team", value: change.newTeam)
                Text(change.file.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text("The change applies to this target, configuration, and SDK. Buildlume saves a backup and checks what Xcode resolves. A signed build is required to verify signing.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Cancel", role: .cancel) { proposed = nil }
                    Spacer()
                    Button("Apply Team") {
                        proposed = nil
                        Task { await apply(change) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(24)
            .frame(width: 500)
        }
    }

    private var filteredInventory: [Entry] {
        guard !filter.isEmpty else { return inventory }
        return inventory.filter { $0.name.localizedStandardContains(filter) || $0.location.localizedStandardContains(filter) }
    }

    private var projectTable: some View {
        HSplitView {
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Filter Projects", text: $filter).textFieldStyle(.plain)
                }
                .padding(12)
                Divider()
                Table(filteredInventory, selection: $selected) {
                    TableColumn("Projects") { row in
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.name).fontWeight(.medium).lineLimit(1)
                                Text(row.registered == nil ? "Discovered" : row.platform)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: row.registered == nil ? "folder" : "app")
                        }
                        .help(row.location)
                    }
                }
                .tableStyle(.inset)
                .environment(\.defaultMinListRowHeight, 38)
                .disabled(modifying)
                Divider()
                HStack {
                    if scanTask != nil {
                        ProgressView().controlSize(.small)
                        Button("Cancel Scan") { stopScan() }
                    } else {
                        Button { showScope = true } label: { Label("Scan Locations…", systemImage: "folder.badge.plus") }
                    }
                    Spacer()
                    Text(filteredInventory.count, format: .number)
                        .monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityLabel("Project count")
                }
                .padding(10)
                if !roots.isEmpty {
                    Text((scanCancelled ? "Scan cancelled · " : "") + "\(visited) examined · \(denied) inaccessible")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding([.horizontal, .bottom], 10)
                }
            }
            .frame(minWidth: 190, idealWidth: 245, maxWidth: 350)
            .background(.background)

            if let entry {
                Form {
                    Section {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(entry.name).font(.title2.bold())
                            Text(entry.location)
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                        }
                        HStack {
                            if let project = entry.registered {
                                Button("Open Build Setup") {
                                    model.selectedProjectId = project.id
                                    model.selection = .distribution
                                }
                            } else if let found = entry.found {
                                Button("Add Project") {
                                    if let project = model.addProject(from: found.url) {
                                        selected = project.id.uuidString
                                    } else { error = "The discovered project is no longer available." }
                                }
                            }
                            if let project = inspection, !project.isSwiftPackage {
                                Button("Open in Xcode") { NSWorkspace.shared.open(project.fileURL) }
                            }
                        }
                        .disabled(modifying)
                    }
                    if let inspection { inspectionControls(inspection) }
                    else if inspecting { ProgressView("Reading Xcode project…").controlSize(.small) }
                    if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                    if let notice {
                        Label(notice, systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    }
                }
                .formStyle(.grouped)
                .frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
            } else {
                EmptyStateView(title: inventory.isEmpty ? "No Projects" : "Select a Project",
                               systemImage: "signature",
                               description: inventory.isEmpty
                                   ? Text("Scan a folder to find an Xcode project or Swift package.")
                                   : Text("Choose a project to view its targets and assign a signing team."))
                    .frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func inspectionControls(_ project: Project) -> some View {
        Section("Build Context") {
            Picker("Scheme or Product", selection: $scheme) {
                Text("Select…").tag("")
                ForEach(metadata?.schemes ?? [], id: \.self) { Text($0).tag($0) }
            }
            if !project.isSwiftPackage {
                Picker("Configuration", selection: $configuration) {
                    ForEach(configurations, id: \.self) { Text($0).tag($0) }
                }
                Picker("Destination", selection: $destination) {
                    let generic = [.macOS] + BuildDestination.defaults
                    ForEach(generic.contains(project.destination) ? generic : generic + [project.destination]) {
                        Text($0.displayName).tag($0)
                    }
                }
                if project.isWorkspace {
                    HStack {
                        TextField("Custom Workspace Configuration", text: $customConfiguration)
                            .onSubmit(useCustomConfiguration)
                        Button("Use", action: useCustomConfiguration)
                            .disabled(customConfiguration.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                HStack {
                    if inspecting { ProgressView().controlSize(.small) }
                    Spacer()
                    Button(targets.isEmpty ? "Load Signing Settings" : "Reload Signing Settings") {
                        Task { await resolve(project, preferredTargetID: selectedTarget) }
                    }
                    .disabled(inspecting || scheme.isEmpty)
                }
            }
        }
        .disabled(modifying)
        .onChange(of: scheme) { _ in clearTargets() }
        .onChange(of: configuration) { _ in clearTargets() }
        .onChange(of: destination) { _ in clearTargets() }

        if project.isSwiftPackage {
            Section("Signing") {
                Text("Team assignment applies to Xcode application targets.").foregroundStyle(.secondary)
            }
        } else if !targets.isEmpty {
            Section("Target Signing") {
                Picker("Target", selection: $selectedTarget) {
                    ForEach(targets) { Text($0.target).tag(Optional($0.id)) }
                }
                if let target {
                    signingDetails(target, project: project)
                }
            }
            .onChange(of: selectedTarget) { _ in team = "" }
            .task(id: target) {
                availableRollback = nil
                guard let inspectedTarget = target else { return }
                let change = await SigningProjectEditor.latestBackup(for: inspectedTarget)
                guard !Task.isCancelled, target == inspectedTarget, let change else { return }
                availableRollback = (inspectedTarget, change)
            }
        }
    }

    @ViewBuilder
    private func signingDetails(_ target: ResolvedTarget, project: Project) -> some View {
        let candidates = target.matchingProfiles(profiles.profiles, team: target.team)
        let compatible = compatibleTeams(target)
        let blocked = modifying || inspecting || target.configuration != configuration
            || model.engine.isBuilding || model.projectIsQueued(project)
        LabeledContent("Bundle Identifier", value: target.bundleIdentifier.isEmpty ? "Unspecified" : target.bundleIdentifier)
        LabeledContent("Platform", value: target.isIOSSimulator ? "iOS Simulator" : target.platform.rawValue)
        LabeledContent("Current Team", value: target.team.isEmpty ? "Unassigned" : teamLabel(target.team))
        LabeledContent("Signing Style", value: target.signingStyle.isEmpty ? "Unspecified" : target.signingStyle)
        LabeledContent("Signing Identity", value: target.identity.isEmpty ? "Unspecified" : target.identity)
        if !target.profile.isEmpty { LabeledContent("Provisioning Profile", value: target.profile) }
        LabeledContent("Availability", value: target.signingAvailability(profiles: profiles.profiles, identities: certificates.identities))
        if !candidates.isEmpty {
            DisclosureGroup("Matching Profiles") {
                ForEach(candidates) { Text($0.name).font(.caption) }
            }
        }
        if target.signingStyle == "Automatic", !target.isIOSSimulator {
            Picker("Assign Team", selection: $team) {
                Text("Select a Team").tag("")
                ForEach(compatible, id: \.self) { id in Text(teamLabel(id)).tag(id) }
            }
            .disabled(blocked || compatible.isEmpty)
            if compatible.isEmpty {
                Button("Manage Apple Accounts…") { showAccounts = true }
                Text("A compatible development certificate or provisioning profile is needed to offer a team here.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else if target.signingStyle == "Manual" {
            Text("Use Signing & Capabilities in Xcode to change manual signing.").font(.caption).foregroundStyle(.secondary)
        }
        if (target.signingStyle == "Automatic" && !target.isIOSSimulator) || availableRollback?.target == target {
            HStack {
                if let availableRollback, availableRollback.target == target {
                    Button("Roll Back…") { pendingRollback = availableRollback.change }.disabled(blocked)
                }
                Spacer()
                if target.signingStyle == "Automatic", !target.isIOSSimulator {
                    Button("Review Team Change…") {
                        do { proposed = try SigningProjectEditor.preview(target, team: team) }
                        catch { self.error = error.localizedDescription }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(blocked || team.isEmpty || team == target.team || !compatible.contains(team))
                }
            }
        }
    }

    private var teams: some View {
        VStack(spacing: 0) {
            Form {
                Section("Apple Accounts") {
                    Picker("Action", selection: $accountAction) {
                        ForEach(AccountAction.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(accountAction.instruction).foregroundStyle(.secondary)
                    Button("Open Xcode for \(accountAction == .add ? "Sign-In" : "Account Removal")") {
                        openXcodeAccounts()
                    }
                    .buttonStyle(.borderedProminent)
                }
                Section("Teams Detected on This Mac") {
                    if teamIDs.isEmpty {
                        Text("No teams found in local certificates or provisioning profiles.").foregroundStyle(.secondary)
                    }
                    ForEach(teamIDs, id: \.self) { id in
                        let local = certificates.identities.filter { $0.teamId == id }
                        let installed = profiles.profiles.filter { $0.teamId == id }
                        DisclosureGroup(isExpanded: Binding(get: { teamDetails == id }, set: {
                            teamDetails = $0 ? id : nil
                        })) {
                            ForEach(local) { identity in
                                LabeledContent(identity.name, value: expiry(identity.expirationDate))
                            }
                            ForEach(installed) { profile in
                                LabeledContent(profile.name, value: expiry(profile.expirationDate))
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(teamLabel(id))
                                Text("\(local.count) identities · \(installed.count) profiles")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let message = accountError ?? profiles.lastError ?? certificates.lastError {
                        Text(message).foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Refresh Signing Assets") { Task { await model.refreshSigning() } }
                    .disabled(profiles.isRefreshing || certificates.isRefreshing)
                if profiles.isRefreshing || certificates.isRefreshing { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { showAccounts = false }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(minWidth: 535, idealWidth: 620, minHeight: 400, idealHeight: 470)
    }

    private func openXcodeAccounts() {
        accountError = nil
        refreshOnReturn = true
        Task {
            let selection = try? await ShellRunner.collect(command: "/usr/bin/xcode-select", arguments: ["--print-path"])
            let path = selection?.first(where: { $0.hasPrefix("/") }) ?? ""
            let selectedXcode = URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent()
            let application = selectedXcode.pathExtension == "app"
                ? selectedXcode : NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode")
            guard let application else {
                refreshOnReturn = false
                accountError = "Xcode could not be located."
                return
            }
            do {
                _ = try await NSWorkspace.shared.openApplication(at: application, configuration: .init())
            } catch {
                refreshOnReturn = false
                accountError = "Xcode could not be opened."
            }
        }
    }

    private func expiry(_ date: Date?) -> String {
        date.map { "Expires " + $0.formatted(date: .abbreviated, time: .omitted) } ?? "Expiration unavailable"
    }

    private func compatibleTeams(_ target: ResolvedTarget) -> [String] {
        teamIDs.filter { id in
            certificates.identities.contains { $0.teamId == id && !$0.isExpired && $0.supportsDevelopment(on: target.platform) }
                || target.matchingProfiles(profiles.profiles, team: id).contains { $0.kind == .development }
        }
    }

    private func teamLabel(_ id: String) -> String {
        profiles.profiles.first { $0.teamId == id }.map { $0.teamName + " (" + id + ")" } ?? id
    }

    private func chooseRoots() {
        let panel = NSOpenPanel()
        panel.title = "Choose Folders or Mounted Volumes to Scan"
        panel.message = "Only the locations selected here are scanned."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        roots = panel.urls
        found = []
        visited = 0
        denied = 0
        scanCancelled = false
        let generation = UUID()
        scanGeneration = generation
        scanTask = Task {
            for await event in ProjectDiscovery.scan(roots) {
                guard !Task.isCancelled, generation == scanGeneration else { return }
                switch event {
                case .found(let project): found.append(project)
                case .progress(let count, let failures): visited = count; denied = failures
                }
            }
            if generation == scanGeneration { scanTask = nil }
        }
    }

    private func stopScan() {
        if scanTask != nil { scanCancelled = true }
        scanTask?.cancel()
        scanTask = nil
        scanGeneration = UUID()
    }

    private func inspect(_ entry: Entry) async {
        var project: Project
        if let saved = entry.registered { project = saved }
        else if let found = entry.found, let location = AppModel.resolveProjectLocation(found.url) {
            project = Project(name: location.name, path: location.path, isWorkspace: location.kind == .xcworkspace)
            project.kindRaw = location.kind.rawValue
        } else { return }
        inspecting = true
        defer { if !Task.isCancelled, selected == entry.id { inspecting = false } }
        inspection = nil
        metadata = nil
        workspaceConfigurations = nil
        customConfiguration = ""
        clearTargets()
        error = nil
        do {
            let result = try await XcodeBuildService.projectItems(for: project)
            let schemes = result.schemes ?? []
            let preferredScheme = project.selectedScheme.flatMap { schemes.contains($0) ? $0 : nil }
            var candidate = project
            candidate.selectedScheme = preferredScheme ?? schemes.first
            if !project.isSwiftPackage, project.platform == .unknown,
               await XcodeBuildService.detectPlatform(for: candidate) == .macOS {
                candidate.destination = .macOS
            }
            guard !Task.isCancelled, selected == entry.id else { return }
            metadata = result
            scheme = candidate.selectedScheme ?? ""
            let available = result.configurations ?? []
            configuration = !available.isEmpty && !available.contains(project.configurationName)
                ? available[0] : project.configurationName
            destination = candidate.destination
            inspection = project
        } catch {
            if !Task.isCancelled, selected == entry.id { self.error = error.localizedDescription }
        }
    }

    private func useCustomConfiguration() {
        let value = customConfiguration.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        configuration = value
        customConfiguration = ""
    }

    private func clearTargets() {
        targets = []
        selectedTarget = nil
        team = ""
        availableRollback = nil
    }

    private func resolvedProject(_ project: Project) -> Project {
        var candidate = project
        candidate.selectedScheme = scheme
        candidate.selectedConfiguration = configuration
        candidate.destination = destination
        return candidate
    }

    private func isCurrentInspection(_ candidate: Project) -> Bool {
        inspection?.id == candidate.id && scheme == candidate.selectedScheme
            && configuration == candidate.configurationName && destination == candidate.destination
    }

    private func resolve(_ project: Project, preferredTargetID: String? = nil) async {
        inspecting = true
        error = nil
        clearTargets()
        let candidate = resolvedProject(project)
        defer { if !Task.isCancelled, inspection?.id == candidate.id { inspecting = false } }
        do {
            let result = try await XcodeBuildService.resolvedTargets(for: candidate)
            guard !Task.isCancelled, isCurrentInspection(candidate) else { return }
            targets = result
            selectedTarget = targets.first(where: { $0.id == preferredTargetID })?.id
                ?? targets.first(where: \.isApplication)?.id ?? targets.first?.id
            if project.isWorkspace, workspaceConfigurations?.scheme != candidate.selectedScheme {
                let names = await XcodeBuildService.memberConfigurations(for: result)
                guard !Task.isCancelled, isCurrentInspection(candidate), let scheme = candidate.selectedScheme else { return }
                workspaceConfigurations = (scheme, names)
            }
        } catch {
            if !Task.isCancelled, isCurrentInspection(candidate) { self.error = error.localizedDescription }
        }
    }

    private func apply(_ change: SigningChange) async {
        guard let project = inspection, let target, target.configuration == configuration, change.matches(target),
              !modifying, !model.projectIsQueued(project) else { return }
        modifying = true
        defer { modifying = false }
        error = nil
        notice = nil
        do {
            try await model.editProject {
                let candidate = resolvedProject(project)
                try await SigningProjectEditor.apply(change) {
                    try await XcodeBuildService.resolvedTargets(for: candidate).contains {
                        change.matches($0) && $0.team == change.newTeam
                    }
                }
            }
            await resolve(project, preferredTargetID: target.id)
            notice = "Xcode resolved the new team. Signing still requires a verified build."
        } catch { self.error = error.localizedDescription }
    }

    private func rollback(_ change: SigningChange) async {
        guard let project = inspection, let target, target.configuration == configuration, change.matches(target),
              !modifying, !model.projectIsQueued(project) else { return }
        modifying = true
        defer { modifying = false }
        error = nil
        notice = nil
        do {
            try await model.editProject {
                try SigningProjectEditor.rollback(change)
                await resolve(project, preferredTargetID: target.id)
                if let restored = self.target, change.matches(restored), restored.team == change.previousTeam {
                    notice = "Xcode resolved the previous signing team."
                } else {
                    notice = "Restored the project file. Xcode could not confirm the previous signing team."
                }
            }
        } catch { self.error = error.localizedDescription }
    }
}
