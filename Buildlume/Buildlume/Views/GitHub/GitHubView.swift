import AppKit
import SwiftUI

/// Sign in to GitHub and manage the selected project's repository: see what
/// changed, commit and push, publish a brand-new repo, watch Actions, and cut a
/// release with the latest build attached.
struct GitHubView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var github: GitHubStore
    @EnvironmentObject private var projects: ProjectStore
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var history: BuildHistoryStore

    @State private var commitMessage = ""
    @State private var showPublishSheet = false
    @State private var creatingRelease: ReleaseProject?
    @State private var editingRelease: ReleaseSelection?
    @State private var reviewingChanges: Project?
    @State private var confirmingPush = false
    @State private var repository = ""
    @State private var branch = ""
    @State private var clonedCheckout: ClonedCheckout?
    @State private var inspectingCheckout: ClonedCheckout?

    private var project: Project? { model.selectedProject }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacing) {
                header

                if github.connection.isSignedIn {
                    accountCard
                    connectionRepositories
                    repositoryCard
                    if github.status.repoFullName != nil {
                        actionsCard
                        releaseCard
                    }
                } else {
                    signInCard
                }

                if let error = github.lastError {
                    banner(error, color: .red, icon: "exclamationmark.triangle.fill")
                }
                if let message = github.lastMessage, github.lastError == nil {
                    banner(message, color: .green, icon: "checkmark.circle.fill")
                }
            }
            .padding(Theme.spacing)
        }
        .task { await github.restore() }
        .onChange(of: github.sessionID) { _ in
            repository = ""
            branch = ""
            clonedCheckout = nil
            inspectingCheckout = nil
            creatingRelease = nil
            editingRelease = nil
            showPublishSheet = false
            confirmingPush = false
        }
        .task(id: project?.id) { await github.refreshStatus(for: project) }
        .sheet(isPresented: $showPublishSheet) {
            PublishRepoSheet(project: project)
        }
        .sheet(item: $inspectingCheckout) { checkout in
            CheckoutProjectsSheet(checkout: checkout)
        }
        .sheet(item: $creatingRelease) { selection in
            PublishReleaseSheet(selection: selection)
        }
        .sheet(item: $editingRelease) { selection in
            EditReleaseSheet(release: selection.release, repository: selection.repository)
        }
        .sheet(item: $reviewingChanges) { project in
            GitChangeReview(project: project)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Repository").font(.title2.weight(.semibold))
                Text(github.status.repoFullName ?? "GitHub")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if github.isWorking { ProgressView().controlSize(.small) }
        }
    }

    // MARK: - Sign in

    private var signInCard: some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "Connect your account", systemImage: "person.badge.key")

                if case .awaitingApproval(let grant) = github.connection {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Enter this code on GitHub — it's already copied to your clipboard.")
                            .font(.callout)
                        HStack(spacing: 12) {
                            Text(grant.userCode)
                                .font(.system(.title, design: .monospaced).weight(.bold))
                                .textSelection(.enabled)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(Color.primary.opacity(0.08),
                                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            Button("Open GitHub Again") { NSWorkspace.shared.open(grant.verificationURL) }
                            Button("Cancel") { github.cancelSignIn() }
                        }
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Waiting for you to approve it in the browser…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("Sign in to push commits, publish repositories, watch Actions, and cut releases without leaving the app.")
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 10) {
                        Button {
                            Task { await github.signInWithBrowser(clientID: settings.settings.githubClientID) }
                        } label: {
                            Label("Sign in with Browser", systemImage: "safari")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(settings.settings.githubClientID.trimmingCharacters(in: .whitespaces).isEmpty || github.isWorking)

                        Button {
                            Task { await github.signInWithGitHubCLI() }
                        } label: {
                            Label("Use GitHub CLI", systemImage: "terminal")
                        }
                        .disabled(github.isWorking)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("OAuth Client ID")
                            .font(.subheadline.weight(.medium))
                        TextField("Iv1.0123456789abcdef", text: Binding(
                            get: { settings.settings.githubClientID },
                            set: { settings.settings.githubClientID = $0 }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 340)
                        Text("Browser sign-in uses GitHub's device flow, which needs an OAuth App ID. Create one at github.com/settings/developers with “Device flow” enabled — no client secret is needed, so the ID is safe to keep here. If you'd rather not, the GitHub CLI option works with no setup.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    // MARK: - Account

    @ViewBuilder
    private var accountCard: some View {
        if let user = github.connection.user {
            GlassPanel {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(user.name ?? user.login).font(.headline)
                        Text("@\(user.login)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Sign Out") { github.signOut() }
                        .disabled(github.isWorking)
                }
            }
        }
    }

    private var repositoryLocked: Bool {
        github.isWorking || !github.canModifyCheckout() || project.map(model.projectIsQueued) == true
    }

    private var selectedRepository: String? {
        github.repositories.first { $0.fullName == repository }?.fullName
    }

    private var connectionRepositories: some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker("GitHub Repository", selection: $repository) {
                        Text("Select…").tag("")
                        ForEach(github.repositories) { repo in Text(repo.fullName).tag(repo.fullName) }
                    }
                    Button(github.repositories.isEmpty ? "Load Repositories" : "Refresh") {
                        Task { await github.loadRepositories() }
                    }
                    .disabled(github.isWorking)
                    Button("Clone…") { cloneRepository() }.disabled(selectedRepository == nil || repositoryLocked)
                    if let project, github.status.isRepository, github.status.repoFullName == nil {
                        Button("Associate") {
                            guard let selectedRepository else { return }
                            Task { await github.manage("Associate", project: project, value: selectedRepository) }
                        }
                        .disabled(selectedRepository == nil || repositoryLocked)
                    }
                }
                if github.hasMoreRepositories {
                    Button("Load More Repositories") { Task { await github.loadRepositories(more: true) } }
                        .disabled(github.isWorking)
                }
                if let checkout = clonedCheckout {
                    HStack {
                        Text("Cloned " + checkout.repository)
                        Button("Find Projects…") { inspectingCheckout = checkout }
                        Button("Choose Project…") { chooseProject(in: checkout) }
                        Button("Reveal Checkout") { FinderActions.reveal(checkout.root) }
                    }
                }
            }
        }
        .onChange(of: github.repositories.map(\.fullName)) { names in
            if !names.contains(repository) { repository = "" }
        }
    }

    private func cloneRepository() {
        guard let selectedRepository else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose a Parent Folder for the Clone"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        Task {
            if let root = await github.clone(selectedRepository, into: destination) {
                clonedCheckout = ClonedCheckout(root: root, repository: selectedRepository)
            }
        }
    }

    private func chooseProject(in checkout: ClonedCheckout) {
        let panel = NSOpenPanel()
        panel.title = "Choose a Project in the Checkout"
        panel.directoryURL = checkout.root
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if model.addProject(from: url) == nil {
            github.lastError = "Select an existing Xcode project, workspace, or Swift package."
        }
    }

    // MARK: - Repository

    private var repositoryCard: some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(title: "Repository", systemImage: "folder.badge.gearshape")

                if project == nil {
                    Text("Select or clone a project to manage its repository.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else if !github.status.isRepository {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("This project isn't a git repository yet.")
                            .font(.callout)
                        Button {
                            showPublishSheet = true
                        } label: {
                            Label("Publish to GitHub…", systemImage: "arrow.up.circle")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(repositoryLocked)
                    }
                } else {
                    HStack {
                        infoRow(label: "Branch", value: github.status.branch, icon: "arrow.triangle.branch")
                        if let project {
                            Picker("Checkout Branch", selection: $branch) {
                                Text("Select…").tag("")
                                ForEach(github.branches, id: \.self) { Text($0).tag($0) }
                            }
                            Button("Switch") { Task { await github.manage("Switch", project: project, value: branch) } }
                                .disabled(branch.isEmpty || !github.status.isClean || repositoryLocked)
                            Button("Fetch") { Task { await github.manage("Fetch", project: project) } }
                                .disabled(github.status.repoFullName == nil || repositoryLocked)
                            Button("Pull") { Task { await github.manage("Pull", project: project) } }
                                .disabled(github.status.repoFullName == nil || !github.status.isClean || repositoryLocked)
                        }
                    }

                    if let repo = github.status.repoFullName {
                        HStack(spacing: 8) {
                            Image(systemName: "link").foregroundStyle(.secondary).frame(width: 18)
                            Text(repo).font(.callout)
                            Spacer()
                            Button("Open on GitHub") { github.openRepositoryInBrowser() }
                                .buttonStyle(.borderless)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("No GitHub remote yet.").font(.callout).foregroundStyle(.secondary)
                            Button {
                                showPublishSheet = true
                            } label: {
                                Label("Publish to GitHub…", systemImage: "arrow.up.circle")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(repositoryLocked)
                        }
                    }

                    Divider()

                    if let project {
                        Button("Review Changes…") { reviewingChanges = project }
                    }
                    if github.status.inspectionFailed {
                        Label("Git could not verify the working tree.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    } else if github.status.hasChanges {
                        Text("\(github.status.changedFiles.count) uncommitted change\(github.status.changedFiles.count == 1 ? "" : "s")")
                            .font(.subheadline.weight(.medium))
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(github.status.changedFiles, id: \.self) { file in
                                Text(file)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    } else if github.status.aheadCount > 0 {
                        Text("\(github.status.aheadCount) commit\(github.status.aheadCount == 1 ? "" : "s") ready to push")
                            .font(.subheadline.weight(.medium))
                    } else {
                        Label("No uncommitted changes", systemImage: "checkmark.circle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }

                    if github.status.repoFullName != nil {
                        HStack(spacing: 8) {
                            TextField("Commit message", text: $commitMessage)
                                .textFieldStyle(.roundedBorder)
                            Button {
                                confirmingPush = true
                            } label: {
                                Label("Commit & Push", systemImage: "arrow.up.circle.fill")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(pushDisabled)
                        }
                        .confirmationDialog(
                            "Push to \(github.status.repoFullName ?? "GitHub")?",
                            isPresented: $confirmingPush,
                            titleVisibility: .visible
                        ) {
                            Button("Push") {
                                Task {
                                    guard let project else { return }
                                    await github.commitAndPush(project: project, message: commitMessage)
                                    commitMessage = ""
                                }
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This stages all listed changes, creates a commit when needed, and pushes to the \(github.status.branch) branch.")
                        }
                    }

                    Button {
                        Task { await github.refreshStatus(for: project) }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    private var pushDisabled: Bool {
        if repositoryLocked || github.status.inspectionFailed { return true }
        let hasSomethingToSend = github.status.hasChanges || github.status.aheadCount > 0
        guard hasSomethingToSend else { return true }
        // A message is only required when there are changes to commit.
        if github.status.hasChanges {
            return commitMessage.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return false
    }

    // MARK: - Actions

    private var actionsCard: some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    SectionHeader(title: "Actions", systemImage: "bolt.horizontal")
                    Spacer()
                    Button {
                        Task { await github.refreshRuns() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                }

                if github.runs.isEmpty {
                    Text("No workflow runs found.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(github.runs.prefix(6)) { run in
                        HStack(spacing: 10) {
                            Image(systemName: run.systemImage)
                                .foregroundStyle(color(for: run.displayState))
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(run.name).font(.callout).lineLimit(1)
                                Text("\(run.branch) • \(run.displayState)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let url = run.htmlURL {
                                Button("View") { NSWorkspace.shared.open(url) }
                                    .buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
        }
    }

    private func color(for state: String) -> Color {
        switch state {
        case "success": return .green
        case "failure": return .red
        case "in_progress", "queued": return .orange
        default: return .secondary
        }
    }

    // MARK: - Release

    private var releaseCard: some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: "Releases", systemImage: "shippingbox")
                if let project, let latest = history.mostRecentSuccess(for: project.id) {
                    Text("Latest build: \(latest.projectName) \(latest.version) (\(latest.buildNumber)) • \(latest.fileName)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("No successful build yet — build the project to attach an artifact.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button(github.releases.isEmpty ? "Load Releases" : "Refresh Releases") {
                        Task { await github.refreshReleases() }
                    }
                    .disabled(github.isWorking)
                    Button("Create Release…") {
                        if let project, let repository = github.status.repoFullName {
                            creatingRelease = ReleaseProject(project: project, repository: repository)
                        }
                    }.disabled(project == nil || repositoryLocked)
                }
                ForEach(github.releases) { release in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(release.name.flatMap { $0.isEmpty ? nil : $0 } ?? release.tag_name).font(.callout.weight(.medium))
                            Text(release.tag_name + (release.draft ? " · Draft" : " · Published"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Edit…") {
                            if let repository = github.status.repoFullName {
                                editingRelease = ReleaseSelection(release: release, repository: repository)
                            }
                        }.disabled(repositoryLocked)
                        if let url = release.html_url, url.scheme == "https", url.host == "github.com" {
                            Link("Open on GitHub", destination: url)
                        }
                    }
                }
                if github.hasMoreReleases {
                    Button("Load More Releases") { Task { await github.refreshReleases(more: true) } }
                        .disabled(github.isWorking)
                }
            }
        }
    }

    // MARK: - Bits

    private func infoRow(label: String, value: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
            Text(label).font(.subheadline.weight(.medium))
            Text(value).font(.callout).foregroundStyle(.secondary)
            Spacer()
        }
    }

    private func banner(_ text: String, color: Color, icon: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Publish repository

private struct PublishRepoSheet: View {
    let project: Project?

    @EnvironmentObject private var github: GitHubStore
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var description = ""
    @State private var isPrivate = true

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Publish to GitHub").font(.title2.weight(.bold))
            Text("Creates a new repository under your account and pushes this project to it.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Form {
                TextField("Repository name", text: $name)
                TextField("Description (optional)", text: $description)
                Picker("Visibility", selection: $isPrivate) {
                    Text("Private").tag(true)
                    Text("Public").tag(false)
                }
                .pickerStyle(.segmented)
            }

            if isPrivate == false {
                Label("A public repository is visible to everyone on the internet.", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Publish") {
                    guard let project else { return }
                    let repoName = name.trimmingCharacters(in: .whitespaces)
                    Task {
                        await github.publish(
                            project: project,
                            name: repoName,
                            isPrivate: isPrivate,
                            description: description.isEmpty ? nil : description
                        )
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || project == nil || github.isWorking)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { if name.isEmpty { name = project?.name ?? "" } }
    }
}

private struct ClonedCheckout: Identifiable {
    let root: URL
    let repository: String
    var id: URL { root }
}

private struct CheckoutProjectsSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let checkout: ClonedCheckout
    @State private var results: [DiscoveredProject] = []
    @State private var selected: String?
    @State private var scan: Task<Void, Never>?
    @State private var didScan = false
    @State private var cancelled = false
    @State private var visited = 0
    @State private var denied = 0
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Projects in \(checkout.repository)").font(.headline)
            Text("Scan the selected checkout for Xcode projects, workspaces, and Swift packages.")
                .foregroundStyle(.secondary)
            Text(checkout.root.path).font(.caption).textSelection(.enabled)
            if !results.isEmpty {
                Table(results, selection: $selected) {
                    TableColumn("Project", value: \.name)
                    TableColumn("Location") { result in
                        Text(relativePath(result.url)).truncationMode(.middle).lineLimit(1)
                    }
                }
                .frame(minHeight: 180)
            } else {
                if scan == nil, didScan, !cancelled {
                    Text("No projects found in this checkout.").foregroundStyle(.secondary)
                }
                Spacer()
            }
            if scan != nil {
                ProgressView("Scanning…").controlSize(.small)
            }
            if didScan {
                Text("\(cancelled ? "Scan Cancelled · " : "")\(visited) items checked · \(denied) unavailable")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                if scan != nil {
                    Button("Stop Scan") { stop() }
                } else {
                    Button(didScan ? "Scan Again" : "Scan Checkout") { start() }
                }
                Spacer()
                Button("Close") { dismiss() }
                Button("Add & Select") {
                    guard let result = results.first(where: { $0.id == selected }) else { return }
                    if model.addProject(from: result.url) != nil { dismiss() }
                    else { error = "The selected project is no longer available." }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selected == nil)
            }
        }
        .padding(18)
        .frame(minWidth: 620, idealWidth: 720, minHeight: 315)
        .onDisappear { stop() }
    }

    private func relativePath(_ url: URL) -> String {
        let root = ProjectDiscovery.pathKey(for: checkout.root.resolvingSymlinksInPath()) + "/"
        let path = ProjectDiscovery.pathKey(for: url)
        return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : path
    }

    private func start() {
        results = []
        selected = nil
        error = nil
        didScan = true
        cancelled = false
        visited = 0
        denied = 0
        scan = Task {
            for await event in ProjectDiscovery.scan([checkout.root]) {
                guard !Task.isCancelled else { return }
                switch event {
                case .found(let project): results.append(project)
                case .progress(let count, let failures): visited = count; denied = failures
                }
            }
            guard !Task.isCancelled else { return }
            results.sort { $0.id < $1.id }
            scan = nil
        }
    }

    private func stop() {
        guard let scan else { return }
        scan.cancel()
        self.scan = nil
        cancelled = true
    }
}

private struct GitChangeReview: View {
    @Environment(\.dismiss) private var dismiss
    let project: Project
    @State private var scope = GitService.ChangeScope.workingTree
    @State private var preview: GitService.ChangePreview?
    @State private var error: String?
    @State private var refresh = 0

    private struct Query: Equatable {
        var scope: GitService.ChangeScope
        var refresh: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Changes in \(project.name)").font(.headline)
            Picker("Change Scope", selection: $scope) {
                ForEach(GitService.ChangeScope.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            Divider()
            if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
                Spacer()
            } else if let preview {
                if preview.text.isEmpty && !preview.truncated {
                    Text("No \(scope.rawValue.lowercased()) changes.").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollView([.horizontal, .vertical]) {
                        Text(verbatim: preview.text)
                            .font(.system(.callout, design: .monospaced))
                            .frame(maxWidth: .infinity, minHeight: 30, alignment: .topLeading)
                            .textSelection(.enabled)
                            .padding(8)
                    }
                    if preview.truncated {
                        Text("The changes exceed the preview limit.").foregroundStyle(.secondary).font(.caption)
                    }
                }
            } else {
                ProgressView("Reading Changes…").controlSize(.small)
                Spacer()
            }
            HStack {
                Button("Refresh") { refresh += 1 }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(minWidth: 620, idealWidth: 780, minHeight: 400, idealHeight: 520)
        .task(id: Query(scope: scope, refresh: refresh)) {
            preview = nil
            error = nil
            do {
                let result = try await GitService.changes(scope, at: project.workingDirectory)
                if !Task.isCancelled { preview = result }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

// MARK: - Publish release

private struct ReleaseProject: Identifiable {
    let project: Project
    let repository: String
    var id: UUID { project.id }
}

private struct ReleaseSelection: Identifiable {
    let release: GitHubService.Release
    let repository: String
    var id: Int { release.id }
}

private struct PublishReleaseSheet: View {
    @EnvironmentObject private var github: GitHubStore
    @EnvironmentObject private var history: BuildHistoryStore
    @Environment(\.dismiss) private var dismiss

    @State private var tag = ""
    @State private var name = ""
    @State private var notes = ""
    @State private var selectedBuildID: UUID?
    @State private var checkoutRevision: String?
    @State private var checkoutError: String?
    @State private var error: String?

    let selection: ReleaseProject

    private var builds: [BuildRecord] {
        history.builds.filter {
            $0.projectId == selection.project.id && $0.status == .success
                && $0.releaseArtifact?.checkout.repository.lowercased() == selection.repository.lowercased()
        }
    }

    private var selectedBuild: BuildRecord? { builds.first { $0.id == selectedBuildID } }

    private var revision: String? {
        if selectedBuildID != nil { return selectedBuild?.releaseArtifact?.checkout.revision }
        return checkoutRevision
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Publish Release").font(.title2.weight(.bold))
            LabeledContent("Repository", value: selection.repository)
            if let revision {
                LabeledContent("Commit", value: String(revision.prefix(12)))
            }

            Form {
                TextField("Tag", text: $tag)
                TextField("Title", text: $name)
                TextField("Notes (optional)", text: $notes, axis: .vertical)
                    .lineLimit(3...6)
                Picker("Build Artifact", selection: $selectedBuildID) {
                    Text("No Attachment").tag(nil as UUID?)
                    ForEach(builds) { build in
                        Text("\(build.fileName) · \(build.configuration) · \(build.date.formatted())").tag(Optional(build.id))
                    }
                }
                if builds.isEmpty {
                    Text("Build from a clean checkout of this repository to attach a verified package.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .onChange(of: selectedBuildID) { _ in error = nil }

            Label("This publishes a release visible to anyone who can see the repository.", systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let message = error ?? (selectedBuildID == nil ? checkoutError : nil) {
                Text(message).foregroundStyle(.red).textSelection(.enabled)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.disabled(github.isWorking)
                Button("Publish") {
                    Task { await publish() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(revision == nil || tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || github.isWorking)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear {
            if let latest = builds.first {
                selectedBuildID = latest.id
                if tag.isEmpty { tag = "v\(latest.version)" }
            }
            if name.isEmpty { name = tag }
        }
        .task {
            do {
                let checkout = try await GitService.releaseCheckout(for: selection.project)
                guard checkout.repository.lowercased() == selection.repository.lowercased() else {
                    throw BuildError.generic("The checkout’s GitHub origin changed. Reopen the release sheet.")
                }
                if !Task.isCancelled { checkoutRevision = checkout.revision }
            } catch { if !Task.isCancelled { checkoutError = error.localizedDescription } }
        }
    }

    private func publish() async {
        guard let revision else { return }
        let build = selectedBuild
        if selectedBuildID != nil, build == nil {
            error = "The selected build is no longer available. Choose another build artifact."
            return
        }
        let tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        let plan = DistributionPlan(destinations: [.github], repository: selection.repository, releaseTag: tag,
                                    releaseTitle: name.isEmpty ? tag : name, releaseNotes: notes.isEmpty ? nil : notes,
                                    expectedRevision: revision)
        error = nil
        do {
            try await github.publishRelease(project: selection.project, plan: plan, build: build)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}


private struct EditReleaseSheet: View {
    @EnvironmentObject private var github: GitHubStore
    @Environment(\.dismiss) private var dismiss
    let release: GitHubService.Release
    let repository: String
    @State private var name = ""
    @State private var notes = ""
    @State private var publish = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit Release").font(.title2.bold())
            Text(repository + " · " + release.tag_name).foregroundStyle(.secondary)
            TextField("Title", text: $name)
            TextField("Release Notes", text: $notes, axis: .vertical).lineLimit(4...10)
            if release.draft { Toggle("Publish this draft", isOn: $publish) }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.disabled(github.isWorking)
                Button(publish ? "Save and Publish" : "Save") {
                    Task {
                        do {
                            try await github.updateRelease(release, repository: repository, name: name,
                                                           notes: notes, publish: publish)
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(github.isWorking)
            }
        }
        .padding(20)
        .frame(width: 500)
        .onAppear { name = release.name ?? release.tag_name; notes = release.body ?? "" }
    }
}
