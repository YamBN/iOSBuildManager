import AppKit
import Foundation

/// Where the app is in the GitHub sign-in process.
enum GitHubConnection: Equatable {
    case signedOut
    /// Browser is open and we're waiting for the user to approve the code.
    case awaitingApproval(DeviceCodeGrant)
    case signedIn(GitHubUser)

    var user: GitHubUser? {
        if case .signedIn(let user) = self { return user }
        return nil
    }

    var isSignedIn: Bool { user != nil }
}

/// Owns GitHub authentication and the actions the UI offers. The access token
/// lives in the Keychain and is only held in memory while in use.
@MainActor
final class GitHubStore: ObservableObject {
    @Published private(set) var connection: GitHubConnection = .signedOut
    @Published private(set) var sessionID = UUID()
    @Published private(set) var isWorking = false
    @Published var lastError: String?
    @Published var lastMessage: String?
    var canModifyCheckout: () -> Bool = { true }

    /// Status of the currently inspected project's working tree.
    @Published private(set) var status: GitStatus = .notARepository
    @Published private(set) var runs: [WorkflowRun] = []

    @Published private(set) var repositories: [GitHubRepo] = []
    @Published private(set) var branches: [String] = []
    @Published private(set) var releases: [GitHubService.Release] = []
    @Published private var repositoryNextPage: Int?
    @Published private var releaseNextPage: Int?
    var hasMoreRepositories: Bool { repositoryNextPage != nil }
    var hasMoreReleases: Bool { releaseNextPage != nil }
    private var refreshID = UUID()

    private var pollTask: Task<Void, Never>?
    private var authorization: UUID?
    private var token: String?
    private var restoreEnabled: Bool
    private let session: URLSession
    private let settings: SettingsStore?
    private let storedToken: () -> String?
    private let cliToken: () async -> String?
    private let persistToken: (String?) -> Bool

    init(settings: SettingsStore? = nil, session: URLSession = .shared,
         storedToken: @escaping () -> String? = { KeychainService.loadToken() },
         cliToken: @escaping () async -> String? = { await GitHubAuthService.tokenFromGitHubCLI() },
         persistToken: @escaping (String?) -> Bool = { token in
             if let token { return KeychainService.save(token: token) }
             return KeychainService.deleteToken()
         }) {
        self.settings = settings
        self.session = session
        self.storedToken = storedToken
        self.cliToken = cliToken
        self.persistToken = persistToken
        self.restoreEnabled = settings?.settings.restoreGitHubSession ?? true
    }

    // MARK: - Sign in / out

    func restore() async {
        guard restoreEnabled, let attempt = beginAuthorization() else { return }
        defer { finishAuthorization(attempt) }
        if let stored = storedToken(), await adopt(token: stored, attempt: attempt, persist: false) { return }
        guard isCurrentAuthorization(attempt), let cli = await cliToken() else { return }
        _ = await adopt(token: cli, attempt: attempt, persist: true)
    }

    /// Starts the OAuth device flow, shows the code, and waits for approval.
    func signInWithBrowser(clientID: String) async {
        guard let attempt = beginAuthorization() else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let grant = try await GitHubAuthService.requestDeviceCode(clientID: clientID)
            guard isCurrentAuthorization(attempt) else { finishAuthorization(attempt); return }
            connection = .awaitingApproval(grant)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(grant.userCode, forType: .string)
            NSWorkspace.shared.open(grant.verificationURL)
            startPolling(clientID: clientID, grant: grant, attempt: attempt)
        } catch {
            if isCurrentAuthorization(attempt) { lastError = error.localizedDescription }
            finishAuthorization(attempt)
        }
    }

    func cancelSignIn() {
        authorization = nil
        pollTask?.cancel()
        pollTask = nil
        if case .awaitingApproval = connection { connection = .signedOut }
    }

    func signInWithGitHubCLI() async {
        guard let attempt = beginAuthorization() else { return }
        isWorking = true
        defer {
            isWorking = false
            finishAuthorization(attempt)
        }
        guard let cli = await cliToken() else {
            if isCurrentAuthorization(attempt) {
                lastError = "The GitHub CLI is unavailable or signed out. Run gh auth login in Terminal."
            }
            return
        }
        _ = await adopt(token: cli, attempt: attempt, persist: true)
    }

    func signOut() {
        cancelSignIn()
        setRestoreEnabled(false)
        let removed = persistToken(nil)
        token = nil
        connection = .signedOut
        sessionID = UUID()
        runs = []
        releases = []
        releaseNextPage = nil
        repositories = []
        repositoryNextPage = nil
        lastError = removed ? nil : "macOS could not remove the saved GitHub sign-in from Keychain."
        lastMessage = "Signed out of Buildlume."
    }

    private func beginAuthorization() -> UUID? {
        guard authorization == nil, !isWorking, !connection.isSignedIn else { return nil }
        let attempt = UUID()
        authorization = attempt
        lastError = nil
        lastMessage = nil
        return attempt
    }

    private func isCurrentAuthorization(_ attempt: UUID) -> Bool {
        authorization == attempt && !Task.isCancelled
    }

    private func finishAuthorization(_ attempt: UUID) {
        guard authorization == attempt else { return }
        authorization = nil
        pollTask = nil
        if case .awaitingApproval = connection { connection = .signedOut }
    }

    private func setRestoreEnabled(_ enabled: Bool) {
        restoreEnabled = enabled
        settings?.settings.restoreGitHubSession = enabled
    }

    private func startPolling(clientID: String, grant: DeviceCodeGrant, attempt: UUID) {
        pollTask = Task { [weak self] in
            guard let self else { return }
            defer { self.finishAuthorization(attempt) }
            var interval = Double(grant.interval)
            let deadline = Date().addingTimeInterval(TimeInterval(grant.expiresIn))
            let expired = "The code expired before it was approved. Try signing in again."
            do {
                while self.isCurrentAuthorization(attempt) {
                    let remaining = deadline.timeIntervalSinceNow
                    guard remaining > 0 else {
                        self.lastError = expired
                        return
                    }
                    try await Task.sleep(for: .seconds(min(interval, remaining)))
                    guard self.isCurrentAuthorization(attempt) else { return }
                    guard Date() < deadline else {
                        self.lastError = expired
                        return
                    }
                    let result = try await GitHubAuthService.poll(clientID: clientID, deviceCode: grant.deviceCode)
                    guard self.isCurrentAuthorization(attempt) else { return }
                    switch result {
                    case .pending: continue
                    case .slowDown:
                        interval += 5
                        continue
                    case .token(let value):
                        _ = await self.adopt(token: value, attempt: attempt, persist: true)
                    case .denied: self.lastError = "Authorization was denied on GitHub."
                    case .expired: self.lastError = expired
                    case .failed(let message): self.lastError = message
                    }
                    return
                }
            } catch {
                if self.isCurrentAuthorization(attempt) { self.lastError = error.localizedDescription }
            }
        }
    }

    private func adopt(token candidate: String, attempt: UUID, persist: Bool) async -> Bool {
        guard isCurrentAuthorization(attempt) else { return false }
        do {
            let user = try await GitHubService.currentUser(token: candidate, session: session)
            guard isCurrentAuthorization(attempt) else { return false }
            token = candidate
            sessionID = UUID()
            connection = .signedIn(user)
            lastError = nil
            if persist {
                let saved = persistToken(candidate)
                setRestoreEnabled(saved)
                if !saved { lastError = "Signed in for this session. macOS could not save the GitHub sign-in in Keychain." }
            }
            lastMessage = "Signed in as \(user.login)."
            return true
        } catch {
            if isCurrentAuthorization(attempt), persist { lastError = error.localizedDescription }
            return false
        }
    }

    // MARK: - Repository status

    func refreshStatus(for project: Project?) async {
        let refresh = UUID()
        refreshID = refresh
        status = .notARepository
        runs = []
        branches = []
        releases = []
        releaseNextPage = nil
        guard let project else { return }
        let current = await GitService.status(at: project.workingDirectory)
        let local = (try? await GitService.branches(at: project.workingDirectory)) ?? []
        guard !Task.isCancelled, refreshID == refresh else { return }
        status = current
        branches = local
        await refreshRuns()
    }

    func loadRepositories(more: Bool = false) async {
        guard let token, !isWorking, let page = more ? repositoryNextPage : 1 else { return }
        let accountSession = sessionID
        isWorking = true
        defer { isWorking = false }
        do {
            let result = try await GitHubService.repositoryPage(token: token, page: page, session: session)
            guard !Task.isCancelled, sessionID == accountSession else { return }
            repositories = Self.uniqueItems((more ? repositories : []) + result.items)
            repositoryNextPage = result.next
            lastError = nil
        } catch {
            if !Task.isCancelled, sessionID == accountSession { lastError = error.localizedDescription }
        }
    }

    private static func uniqueItems<Item: Identifiable>(_ items: [Item]) -> [Item] {
        var seen = Set<Item.ID>()
        return items.filter { seen.insert($0.id).inserted }
    }

    func clone(_ repo: String, into folder: URL) async -> URL? {
        guard let token, !isWorking, repositories.contains(where: { $0.fullName == repo }) else { return nil }
        let accountSession = sessionID
        isWorking = true
        defer { isWorking = false }
        do {
            let output = try await GitService.clone(repo, into: folder, token: token)
            guard !Task.isCancelled, accountSession == sessionID else { return nil }
            lastError = nil
            return output
        } catch {
            if !Task.isCancelled, accountSession == sessionID { lastError = error.localizedDescription }
            return nil
        }
    }

    func manage(_ action: String, project: Project, value: String = "") async {
        guard !isWorking else { return }
        guard canModifyCheckout() else { lastError = "Wait for the current build or project edit to finish."; return }
        isWorking = true
        defer { isWorking = false }
        let directory = project.workingDirectory
        do {
            switch action {
            case "Switch":
                try await GitService.switchBranch(value, at: directory)
            case "Associate":
                guard (await GitService.status(at: directory)).isRepository else {
                    throw BuildError.generic("Initialize the local Git checkout before associating its origin.")
                }
                guard connection.isSignedIn, repositories.contains(where: { $0.fullName == value }) else {
                    throw BuildError.generic("Select a repository from the current GitHub account.")
                }
                try await GitService.setRemote(repoFullName: value, at: directory)
            case "Fetch", "Pull":
                guard let token, let repo = (await GitService.status(at: directory)).repoFullName else {
                    throw BuildError.generic("Connect GitHub and associate a repository first.")
                }
                if action == "Fetch" { try await GitService.fetch(at: directory, repo: repo, token: token) }
                else { try await GitService.pull(at: directory, repo: repo, token: token) }
            default: return
            }
            lastError = nil
            lastMessage = action + " completed."
        } catch { lastError = error.localizedDescription }
        await refreshStatus(for: project)
    }

    func refreshReleases(more: Bool = false) async {
        guard let token, let repo = status.repoFullName, !isWorking, let page = more ? releaseNextPage : 1 else { return }
        let selection = refreshID
        let accountSession = sessionID
        isWorking = true
        defer { isWorking = false }
        do {
            let result = try await GitHubService.releasePage(token: token, repo: repo, page: page, session: session)
            guard !Task.isCancelled, sessionID == accountSession, refreshID == selection else { return }
            releases = Self.uniqueItems((more ? releases : []) + result.items)
            releaseNextPage = result.next
            lastError = nil
        } catch {
            if !Task.isCancelled, sessionID == accountSession, refreshID == selection { lastError = error.localizedDescription }
        }
    }

    func updateRelease(_ release: GitHubService.Release, repository: String,
                       name: String, notes: String, publish: Bool) async throws {
        guard !isWorking, canModifyCheckout(), let token, status.repoFullName == repository else {
            throw BuildError.generic("The repository selection or GitHub session changed.")
        }
        let selection = refreshID
        let accountSession = sessionID
        isWorking = true
        defer { isWorking = false }
        let updated = try await GitHubService.updateRelease(token: token, repo: repository, id: release.id,
                                                           name: name, notes: notes, publish: publish, session: session)
        guard updated.id == release.id else { throw BuildError.generic("GitHub returned a different release.") }
        if sessionID == accountSession, refreshID == selection {
            releases = releases.map { $0.id == updated.id ? updated : $0 }
            lastMessage = publish ? "Published release \(release.tag_name)." : "Updated release \(release.tag_name)."
        }
    }

    func deliverRelease(_ plan: DistributionPlan, artifact: URL, sha256: String, savedReleaseID: Int?,
                        recordRelease: (Int) throws -> Void) async throws -> String {
        guard !isWorking, let token = token ?? (restoreEnabled ? storedToken() : nil) else {
            throw BuildError.generic("GitHub is busy or signed out.")
        }
        isWorking = true
        defer { isWorking = false }
        return try await GitHubService.deliverRelease(plan, token: token, artifact: artifact, sha256: sha256,
                                                       savedReleaseID: savedReleaseID, session: session, recordRelease: recordRelease)
    }

    func refreshRuns() async {
        let refresh = refreshID
        guard let token, let repo = status.repoFullName else {
            runs = []
            return
        }
        do {
            let fetched = try await GitHubService.workflowRuns(token: token, repoFullName: repo, session: session)
            if refresh == refreshID, self.token == token, !Task.isCancelled { runs = fetched }
        } catch {
            if refresh == refreshID, self.token == token, !Task.isCancelled { runs = [] }
        }
    }

    // MARK: - Actions

    /// Stages everything, commits, and pushes the current branch.
    func commitAndPush(project: Project, message: String) async {
        guard !isWorking else { return }
        guard canModifyCheckout() else { lastError = "Wait for the current build or project edit to finish."; return }
        guard let token else { lastError = "Not signed in to GitHub."; return }
        isWorking = true
        defer { isWorking = false }
        let live = await GitService.status(at: project.workingDirectory)
        guard !live.inspectionFailed, let repo = live.repoFullName, live.branch != "HEAD", !live.branch.isEmpty else {
            lastError = "Verify the checkout and select a local branch with a GitHub origin."
            return
        }
        let directory = project.workingDirectory
        do {
            if live.hasChanges {
                guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BuildError.generic("Enter a commit message.") }
                try await GitService.stageAll(at: directory)
                try await GitService.commit(message: message, at: directory)
            }
            let branch = await GitService.currentBranch(at: directory)
            try await GitService.push(at: directory, branch: branch, repoFullName: repo, token: token, setUpstream: true)
            lastMessage = "Pushed to \(repo) (\(branch))."
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        await refreshStatus(for: project)
    }

    /// Creates a GitHub repository for a project and pushes the first commit.
    func publish(project: Project, name: String, isPrivate: Bool, description: String?) async {
        guard !isWorking else { return }
        guard canModifyCheckout() else { lastError = "Wait for the current build or project edit to finish."; return }
        guard let token else { lastError = "Not signed in to GitHub."; return }
        isWorking = true
        defer { isWorking = false }
        let directory = project.workingDirectory
        do {
            let live = await GitService.status(at: directory)
            guard !live.inspectionFailed, !live.isRepository || (live.branch != "HEAD" && live.repoFullName == nil),
                  !(await GitService.hasOrigin(at: directory)) else {
                throw BuildError.generic("This checkout already has an origin or has a detached HEAD.")
            }
            if !live.isRepository { try await GitService.initRepository(at: directory) }
            let repo = try await GitHubService.createUserRepository(
                token: token, name: name, isPrivate: isPrivate, description: description
            )
            try await GitService.stageAll(at: directory)
            // An empty commit is fine here; a brand-new repo needs one commit
            // before it has a branch to push.
            try? await GitService.commit(message: "Initial commit", at: directory)
            try await GitService.setRemote(repoFullName: repo.fullName, at: directory)
            let branch = await GitService.currentBranch(at: directory)
            try await GitService.push(
                at: directory, branch: branch, repoFullName: repo.fullName, token: token, setUpstream: true
            )
            lastMessage = "Published to \(repo.fullName)."
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        await refreshStatus(for: project)
    }

    func publishRelease(project: Project, plan: DistributionPlan, build: BuildRecord?) async throws {
        guard !isWorking, canModifyCheckout(), let token,
              let repo = plan.repository, status.repoFullName == repo else {
            throw BuildError.generic("The repository selection or GitHub session changed, or a build is running.")
        }
        isWorking = true
        defer { isWorking = false }
        try plan.validateConfiguration()
        let savedArtifact = try build?.verifiedReleaseArtifact(for: project.id, plan: plan)
        if savedArtifact == nil {
            try await GitService.verifyReleaseCheckout(for: project, plan: plan)
        } else {
            let checkout = await GitService.status(at: project.workingDirectory)
            guard checkout.repoFullName?.lowercased() == repo.lowercased() else {
                throw BuildError.generic("The checkout’s GitHub origin changed. Reopen the release sheet.")
            }
        }
        var draftCreated = false
        func publish(artifact: URL?, sha256: String?) async throws -> String {
            try await GitHubService.deliverRelease(plan, token: token, artifact: artifact, sha256: sha256,
                                                   savedReleaseID: nil, session: session) { _ in draftCreated = true }
        }
        do {
            if let build, let savedArtifact {
                lastMessage = try await savedArtifact.withVerifiedPackage(at: build.outputURL) { snapshot in
                    try await publish(artifact: snapshot, sha256: savedArtifact.sha256)
                }
            } else {
                lastMessage = try await publish(artifact: nil, sha256: nil)
            }
            lastError = nil
        } catch {
            if draftCreated {
                throw BuildError.generic(error.localizedDescription + " Review the release and its assets before retrying.")
            }
            throw error
        }
        if let fetched = try? await GitHubService.releasePage(token: token, repo: repo, session: session),
           status.repoFullName == repo, self.token == token {
            if releases.isEmpty { releaseNextPage = fetched.next }
            releases = Self.uniqueItems(fetched.items + releases)
        }
    }

    /// Opens the repository on github.com.
    func openRepositoryInBrowser() {
        guard let repo = status.repoFullName,
              let url = URL(string: "https://github.com/\(repo)") else { return }
        NSWorkspace.shared.open(url)
    }
}
