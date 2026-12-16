import Foundation

/// Snapshot of a working tree, as shown in the GitHub section.
struct GitStatus: Sendable, Hashable {
    var isRepository: Bool
    var branch: String
    var changedFiles: [String]
    var remoteURL: String?
    var aheadCount: Int
    var inspectionFailed = false

    var hasChanges: Bool { !changedFiles.isEmpty }
    var isClean: Bool { isRepository && !inspectionFailed && !hasChanges }

    /// "owner/name" parsed from the origin remote, when there is one.
    var repoFullName: String? { remoteURL.flatMap(GitService.repoFullName(fromRemote:)) }

    static let notARepository = GitStatus(
        isRepository: false, branch: "", changedFiles: [], remoteURL: nil, aheadCount: 0
    )
}

/// Runs `git` in a project directory. Read-only queries are safe to call
/// freely; anything that writes history or contacts the remote is only invoked
/// from an explicit, confirmed user action in the UI.
enum GitService {
    static let gitPath = "/usr/bin/git"

    enum ChangeScope: String, CaseIterable, Identifiable, Sendable {
        case workingTree = "Working Tree"
        case staged = "Staged"
        case untracked = "Untracked"

        var id: Self { self }
    }

    struct ChangePreview: Sendable {
        var text: String
        var truncated: Bool
    }

    // MARK: - Queries

    static func status(at directory: URL) async -> GitStatus {
        guard let inside = try? await runStrict(["rev-parse", "--is-inside-work-tree"], at: directory),
              inside == ["true"]
        else { return .notARepository }

        let branch = (try? await runStrict(["symbolic-ref", "--quiet", "--short", "HEAD"], at: directory))?.first ?? "HEAD"
        let porcelain = try? await runStrict(
            ["status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none"], at: directory)
        let remote = (try? await run(["remote", "get-url", "origin"], at: directory))?
            .joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let ahead = (try? await run(["rev-list", "--count", "@{u}..HEAD"], at: directory))?
            .joined().trimmingCharacters(in: .whitespacesAndNewlines)

        return GitStatus(
            isRepository: true,
            branch: branch,
            changedFiles: parseChangedFiles(porcelain ?? []),
            remoteURL: remote.flatMap(repoFullName(fromRemote:)).map(publicRemote(repoFullName:)),
            aheadCount: Int(ahead ?? "") ?? 0,
            inspectionFailed: porcelain == nil
        )
    }

    /// Parses `git status --porcelain` lines into display paths.
    static func parseChangedFiles(_ lines: [String]) -> [String] {
        lines.compactMap { raw in
            // Format is "XY <path>"; the two status columns are always present.
            guard raw.count > 3 else { return nil }
            let path = String(raw.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            return path.isEmpty ? nil : path
        }
    }

    static func changes(_ scope: ChangeScope, at directory: URL, byteLimit: Int = 128 * 1024) async throws -> ChangePreview {
        let root = try await runStrict(["rev-parse", "--show-toplevel"], at: directory).joined(separator: "\n")
        let workingDirectory = URL(fileURLWithPath: root, isDirectory: true)
        var arguments = ["--no-pager", "-c", "core.quotePath=false"]
        if scope == .untracked {
            arguments += ["ls-files", "--others", "--exclude-standard", "--full-name"]
        } else {
            arguments += ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-relative"]
            if scope == .staged { arguments.append("--cached") }
            arguments.append("--")
        }

        var lines: [String] = []
        var remaining = byteLimit
        var truncated = false
        do {
            for try await line in ShellRunner.stream(command: gitPath, arguments: arguments, cwd: workingDirectory,
                                                     environment: ["GIT_OPTIONAL_LOCKS": "0"], includeStandardError: false) {
                let size = line.utf8.count + 1
                if !truncated, size <= remaining {
                    lines.append(line)
                    remaining -= size
                } else {
                    truncated = true
                }
            }
        } catch {
            try Task.checkCancellation()
            throw BuildError.generic("Git could not read the selected changes.")
        }
        try Task.checkCancellation()
        return ChangePreview(text: lines.joined(separator: "\n"), truncated: truncated)
    }

    /// Extracts "owner/name" from an https or ssh GitHub remote URL.
    static func repoFullName(fromRemote remote: String) -> String? {
        let value = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        let sshPrefix = "git@github.com:"
        let path: String
        if value.hasPrefix(sshPrefix) {
            path = String(value.dropFirst(sshPrefix.count))
        } else if let url = URLComponents(string: value), url.host?.lowercased() == "github.com",
                  let scheme = url.scheme, ["https", "ssh"].contains(scheme),
                  url.query == nil, url.fragment == nil {
            path = String(url.path.dropFirst())
        } else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard parts.count == 2, parts.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains)
        }) else { return nil }
        let name = parts[1].hasSuffix(".git") ? parts[1].dropLast(4) : parts[1]
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        return "\(parts[0])/\(name)"
    }

    static func revision(at directory: URL) async throws -> String {
        try await runStrict(["rev-parse", "--verify", "HEAD"], at: directory).joined()
    }

    struct ReleaseCheckout: Codable, Hashable, Sendable {
        let repository: String
        let revision: String

        func matches(repository: String?, revision: String?) -> Bool {
            self.repository.lowercased() == repository?.lowercased() && self.revision == revision
        }
    }

    static func releaseCheckout(for project: Project) async throws -> ReleaseCheckout {
        let directory = project.workingDirectory.resolvingSymlinksInPath()
        let checkout = await status(at: directory)
        guard checkout.isClean, let repo = checkout.repoFullName else {
            throw BuildError.generic("Associate a GitHub origin and verify that the checkout is clean before publishing.")
        }
        let entry: String
        switch project.kind {
        case .xcodeproj: entry = "project.pbxproj"
        case .xcworkspace: entry = "contents.xcworkspacedata"
        case .swiftPackage: entry = "Package.swift"
        }
        let source = project.fileURL.resolvingSymlinksInPath().appendingPathComponent(entry)
        guard FileManager.default.isReadableFile(atPath: source.path),
              source.resolvingSymlinksInPath() == source.standardizedFileURL,
              (try? await runStrict(["--literal-pathspecs", "ls-files", "--error-unmatch", "--", source.path], at: directory)) != nil else {
            throw BuildError.generic("Commit the selected Xcode project, workspace, or package manifest to the associated checkout before publishing.")
        }
        return ReleaseCheckout(repository: repo, revision: try await revision(at: directory))
    }

    static func verifyReleaseCheckout(for project: Project, plan: DistributionPlan) async throws {
        let checkout = try await releaseCheckout(for: project)
        guard checkout.matches(repository: plan.repository, revision: plan.expectedRevision) else {
            throw BuildError.generic("The checkout no longer matches the requested release revision and GitHub origin.")
        }
    }

    static func hasOrigin(at directory: URL) async -> Bool {
        (try? await runStrict(["remote", "get-url", "origin"], at: directory)) != nil
    }

    static func branches(at directory: URL) async throws -> [String] {
        try await runStrict(["for-each-ref", "--format=%(refname:short)", "refs/heads", "refs/remotes/origin"], at: directory)
            .filter { $0 != "origin/HEAD" }
    }

    static func switchBranch(_ branch: String, at directory: URL) async throws {
        let status = await status(at: directory)
        guard status.isClean else { throw BuildError.generic("Verify a clean checkout before switching branches.") }
        let local = try await runStrict(["for-each-ref", "--format=%(refname:short)", "refs/heads"], at: directory)
        if local.contains(branch) {
            try await runStrict(["switch", "--no-guess", "--", branch], at: directory)
        } else {
            let remote = try await runStrict(["for-each-ref", "--format=%(refname:short)", "refs/remotes/origin"], at: directory)
            guard remote.contains(branch), branch != "origin/HEAD" else { throw BuildError.generic("The selected branch no longer exists.") }
            try await runStrict(["switch", "--track", "--", branch], at: directory)
        }
    }

    static func fetch(at directory: URL, repo: String, token: String) async throws {
        try await runAuthenticated(["fetch", publicRemote(repoFullName: repo), "refs/heads/*:refs/remotes/origin/*"],
                                   at: directory, token: token)
    }

    static func pull(at directory: URL, repo: String, token: String) async throws {
        let state = await status(at: directory)
        guard state.repoFullName == repo, state.isClean, !state.branch.isEmpty, state.branch != "HEAD",
              try await runStrict(["config", "--get", "branch.\(state.branch).remote"], at: directory).joined() == "origin" else {
            throw BuildError.generic("Pull requires a clean local branch tracking origin.")
        }
        let reference = try await runStrict(["config", "--get", "branch.\(state.branch).merge"], at: directory).joined()
        guard reference.hasPrefix("refs/heads/") else { throw BuildError.generic("The upstream branch is unavailable.") }
        try await runAuthenticated(["pull", "--ff-only", publicRemote(repoFullName: repo), reference], at: directory, token: token)
    }

    static func clone(_ repo: String, into directory: URL, token: String) async throws -> URL {
        guard repoFullName(fromRemote: publicRemote(repoFullName: repo)) == repo,
              let name = repo.split(separator: "/").last else { throw BuildError.generic("Choose a valid GitHub repository.") }
        let output = directory.appendingPathComponent(String(name), isDirectory: true)
        guard !FileManager.default.fileExists(atPath: output.path) else { throw BuildError.generic("The clone folder already exists.") }
        try await runAuthenticated(["clone", "--", publicRemote(repoFullName: repo), output.path], at: directory, token: token)
        return output
    }

    // MARK: - Mutations (only from explicit user actions)

    static func initRepository(at directory: URL, defaultBranch: String = "main") async throws {
        try await runStrict(["init", "-b", defaultBranch], at: directory)
    }

    static func stageAll(at directory: URL) async throws {
        try await runStrict(["add", "-A"], at: directory)
    }

    static func commit(message: String, at directory: URL) async throws {
        try await runStrict(["commit", "-m", message], at: directory)
    }

    /// Points `origin` at the public https URL (never one containing a token).
    static func setRemote(repoFullName: String, at directory: URL) async throws {
        let url = publicRemote(repoFullName: repoFullName)
        let existing = try? await run(["remote", "get-url", "origin"], at: directory)
        let hasOrigin = !((existing?.joined() ?? "").contains("No such remote"))
            && !((existing?.joined() ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        if hasOrigin {
            guard existing?.joined() == url || existing.flatMap({ Self.repoFullName(fromRemote: $0.joined()) }) == repoFullName else {
                throw BuildError.generic("This checkout already has a different origin.")
            }
            return
        }
        try await runStrict(["remote", "add", "origin", url], at: directory)
    }

    static func push(at directory: URL, branch: String, repoFullName: String, token: String, setUpstream: Bool) async throws {
        let actual = await status(at: directory)
        guard actual.repoFullName == repoFullName, actual.branch == branch, !branch.isEmpty, branch != "HEAD" else {
            throw BuildError.generic("Select a local branch with a matching GitHub origin.")
        }
        // Use a verified canonical URL instead of a separately configured push URL.
        try await runAuthenticated(["push", publicRemote(repoFullName: repoFullName), "HEAD:refs/heads/" + branch],
                                   at: directory, token: token)
        if setUpstream {
            let existing = try? await runStrict(["config", "--get", "branch.\(branch).remote"], at: directory)
            if existing == nil {
                try await runStrict(["config", "branch.\(branch).remote", "origin"], at: directory)
                try await runStrict(["config", "branch.\(branch).merge", "refs/heads/" + branch], at: directory)
            }
        }
    }

    private static func runAuthenticated(_ arguments: [String], at directory: URL, token: String) async throws {
        let auth = Data(("x-access-token:" + token).utf8).base64EncodedString()
        try await runStrict(arguments, at: directory, redacting: [token, auth], environment: [
            "GIT_CONFIG_COUNT": "2",
            "GIT_CONFIG_KEY_0": "http.https://github.com/.extraHeader",
            "GIT_CONFIG_VALUE_0": "Authorization: Basic " + auth,
            "GIT_CONFIG_KEY_1": "http.followRedirects",
            "GIT_CONFIG_VALUE_1": "false",
            "GIT_TERMINAL_PROMPT": "0", "GIT_TRACE": "0", "GIT_TRACE_CURL": "0", "GIT_CURL_VERBOSE": "0"
        ])
    }

    static func currentBranch(at directory: URL) async -> String {
        (try? await runStrict(["symbolic-ref", "--quiet", "--short", "HEAD"], at: directory))?.first ?? "HEAD"
    }

    // MARK: - Plumbing

    static func publicRemote(repoFullName: String) -> String {
        "https://github.com/\(repoFullName).git"
    }

    /// Removes secrets from text that may be shown to the user or logged.
    static func redact(_ text: String, secrets: [String]) -> String {
        var output = text
        for secret in secrets where !secret.isEmpty {
            output = output.replacingOccurrences(of: secret, with: "***")
        }
        return output
    }

    /// Non-throwing run used for queries, where a non-zero exit is a normal
    /// answer (e.g. "not a repository").
    @discardableResult
    private static func run(_ arguments: [String], at directory: URL) async throws -> [String] {
        try await ShellRunner.collect(command: gitPath, arguments: arguments, cwd: directory)
    }

    /// Throwing run used for mutations, so a failed commit or push surfaces as
    /// an error with git's own message rather than passing silently.
    @discardableResult
    private static func runStrict(_ arguments: [String], at directory: URL, redacting secrets: [String] = [], environment: [String: String]? = nil) async throws -> [String] {
        var lines: [String] = []
        do {
            for try await line in ShellRunner.stream(command: gitPath, arguments: arguments, cwd: directory, throwOnNonZero: true, environment: environment) {
                lines.append(line)
            }
            return lines
        } catch {
            let detail = redact(lines.suffix(6).joined(separator: "\n"), secrets: secrets)
                .replacingOccurrences(of: #"(?i)(https?://)[^/\s@]+@"#, with: "$1[redacted]@", options: .regularExpression)
            let command = redact("git " + arguments.joined(separator: " "), secrets: secrets)
            throw GitError.commandFailed(command: command, detail: detail)
        }
    }
}

enum GitError: LocalizedError {
    case commandFailed(command: String, detail: String)

    var errorDescription: String? {
        switch self {
        case .commandFailed(let command, let detail):
            return detail.isEmpty ? "`\(command)` failed." : detail
        }
    }
}
