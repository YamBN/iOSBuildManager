import Foundation

struct GitHubUser: Sendable, Hashable {
    var login: String
    var name: String?
    var avatarURL: URL?
}

struct GitHubRepo: Sendable, Hashable, Identifiable {
    var id: Int
    var fullName: String     // "owner/name"
    var htmlURL: URL?
    var isPrivate: Bool
    var defaultBranch: String
}

struct WorkflowRun: Sendable, Hashable, Identifiable {
    var id: Int
    var name: String
    var status: String        // queued | in_progress | completed
    var conclusion: String?   // success | failure | cancelled | …
    var branch: String
    var htmlURL: URL?
    var createdAt: Date?

    /// Combined state for display: a run that's still going has no conclusion.
    var displayState: String { conclusion ?? status }

    var systemImage: String {
        switch displayState {
        case "success": return "checkmark.circle.fill"
        case "failure": return "xmark.circle.fill"
        case "cancelled": return "slash.circle.fill"
        case "in_progress", "queued": return "clock.fill"
        default: return "circle"
        }
    }
}

enum GitHubAPIError: LocalizedError {
    case notAuthenticated
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .notAuthenticated: return "Not signed in to GitHub."
        case .http(let code, let message): return "GitHub API \(code): \(message)"
        }
    }
}

/// Thin GitHub REST client covering what the app needs: identity, repositories,
/// Actions runs, and releases.
enum GitHubService {
    static let apiRoot = URL(string: "https://api.github.com")!
    static let uploadRoot = "https://uploads.github.com"

    // MARK: - Identity

    static func currentUser(token: String, session: URLSession = .shared) async throws -> GitHubUser {
        let data = try await get("/user", token: token, session: session)
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let login = json["login"] as? String
        else { throw GitHubAPIError.http(0, "Unexpected /user response") }
        return GitHubUser(
            login: login,
            name: json["name"] as? String,
            avatarURL: (json["avatar_url"] as? String).flatMap(URL.init(string:))
        )
    }

    // MARK: - Repositories

    struct Page<Item: Sendable>: Sendable {
        let items: [Item]
        let next: Int?
    }

    static func repositoryPage(token: String, page: Int, session: URLSession = .shared) async throws -> Page<GitHubRepo> {
        let path = "/user/repos?per_page=100&sort=updated&page=\(page)"
        let (data, response) = try await request("GET", path, token: token, json: nil, session: session)
        guard let objects = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw GitHubAPIError.http(0, "Unexpected repository list response.")
        }
        let items = objects.compactMap(parseRepo)
        guard items.count == objects.count else {
            throw GitHubAPIError.http(0, "The repository list contained an invalid entry.")
        }
        return Page(items: items, next: try nextPage(in: response, after: page))
    }

    static func parseRepos(_ data: Data) -> [GitHubRepo] {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return [] }
        return array.compactMap(parseRepo)
    }

    static func parseRepo(_ json: [String: Any]) -> GitHubRepo? {
        guard let id = json["id"] as? Int, let fullName = json["full_name"] as? String else { return nil }
        return GitHubRepo(
            id: id,
            fullName: fullName,
            htmlURL: (json["html_url"] as? String).flatMap(URL.init(string:)),
            isPrivate: json["private"] as? Bool ?? false,
            defaultBranch: json["default_branch"] as? String ?? "main"
        )
    }

    /// Creates a repository under the authenticated user.
    static func createUserRepository(token: String, name: String, isPrivate: Bool, description: String?) async throws -> GitHubRepo {
        var body: [String: Any] = ["name": name, "private": isPrivate]
        if let description, !description.isEmpty { body["description"] = description }
        let data = try await send("POST", "/user/repos", token: token, json: body)
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let repo = parseRepo(json)
        else { throw GitHubAPIError.http(0, "Unexpected create-repo response") }
        return repo
    }

    // MARK: - Actions

    static func workflowRuns(token: String, repoFullName: String, limit: Int = 10, session: URLSession = .shared) async throws -> [WorkflowRun] {
        let data = try await get("/repos/\(repoFullName)/actions/runs?per_page=\(limit)", token: token, session: session)
        return parseWorkflowRuns(data)
    }

    static func parseWorkflowRuns(_ data: Data) -> [WorkflowRun] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let runs = root["workflow_runs"] as? [[String: Any]] else { return [] }
        let formatter = ISO8601DateFormatter()
        return runs.compactMap { json in
            guard let id = json["id"] as? Int else { return nil }
            return WorkflowRun(
                id: id,
                name: json["name"] as? String ?? "Workflow",
                status: json["status"] as? String ?? "",
                conclusion: json["conclusion"] as? String,
                branch: json["head_branch"] as? String ?? "",
                htmlURL: (json["html_url"] as? String).flatMap(URL.init(string:)),
                createdAt: (json["created_at"] as? String).flatMap { formatter.date(from: $0) }
            )
        }
    }

    // MARK: - Releases

    /// Creates a release and returns its id plus the asset upload URL template.
    static func createRelease(
        token: String,
        repoFullName: String,
        tag: String,
        name: String,
        body: String?,
        isDraft: Bool,
        target: String? = nil,
        session: URLSession = .shared
    ) async throws -> (id: Int, htmlURL: URL?) {
        var payload: [String: Any] = [
            "tag_name": tag,
            "name": name,
            "draft": isDraft,
        ]
        if let body { payload["body"] = body }
        if let target { payload["target_commitish"] = target }
        let data = try await send("POST", "/repos/\(repoFullName)/releases", token: token, json: payload, session: session)
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = json["id"] as? Int
        else { throw GitHubAPIError.http(0, "Unexpected create-release response") }
        return (id, (json["html_url"] as? String).flatMap(URL.init(string:)))
    }

    struct Release: Decodable, Identifiable, Sendable {
        var id: Int
        var tag_name: String
        var draft: Bool
        var target_commitish: String
        var name: String?
        var body: String?
        var html_url: URL?
    }

    static func releasePage(token: String, repo: String, page: Int = 1, session: URLSession = .shared) async throws -> Page<Release> {
        let path = "/repos/\(repo)/releases?per_page=100&page=\(page)"
        let (data, response) = try await request("GET", path, token: token, json: nil, session: session)
        return Page(items: try JSONDecoder().decode([Release].self, from: data), next: try nextPage(in: response, after: page))
    }

    static func updateRelease(token: String, repo: String, id: Int, name: String, notes: String, publish: Bool,
                              session: URLSession = .shared) async throws -> Release {
        var changes: [String: Any] = ["name": name, "body": notes]
        if publish { changes["draft"] = false }
        let data = try await send("PATCH", "/repos/\(repo)/releases/\(id)", token: token, json: changes, session: session)
        return try JSONDecoder().decode(Release.self, from: data)
    }

    static func release(token: String, repo: String, tag: String, session: URLSession = .shared) async throws -> Release? {
        var match: Release?
        var page = 1
        for _ in 1...20 {
            let releases = try await releasePage(token: token, repo: repo, page: page, session: session)
            for candidate in releases.items where candidate.tag_name == tag {
                guard match == nil || match?.id == candidate.id else {
                    throw BuildError.generic("Multiple releases use this tag. Resolve the ambiguity on GitHub.")
                }
                match = candidate
            }
            guard let next = releases.next else { return match }
            page = next
        }
        throw BuildError.generic("The release list is too large to verify this tag safely.")
    }

    private struct ReleaseAsset: Decodable {
        var name: String
        var state: String
        var digest: String?

        func matches(sha256: String) -> Bool {
            state == "uploaded" && digest?.lowercased() == "sha256:" + sha256
        }
    }

    private static func releaseAsset(token: String, repo: String, id: Int, name: String, session: URLSession) async throws -> ReleaseAsset? {
        for page in 1...20 {
            let data = try await get("/repos/\(repo)/releases/\(id)/assets?per_page=100&page=\(page)",
                                     token: token, session: session)
            let assets = try JSONDecoder().decode([ReleaseAsset].self, from: data)
            if let asset = assets.first(where: { $0.name == name }) { return asset }
            if assets.count < 100 { return nil }
        }
        throw BuildError.generic("GitHub returned too many assets to check this filename.")
    }

    @MainActor
    static func deliverRelease(_ plan: DistributionPlan, token: String, artifact: URL?, sha256: String?,
                               savedReleaseID: Int?, session: URLSession = .shared,
                               recordRelease: (Int) throws -> Void) async throws -> String {
        guard let repo = plan.repository, let tag = plan.releaseTag, let revision = plan.expectedRevision else {
            throw BuildError.generic("A release must have a repository, tag and verified revision.")
        }
        guard (artifact == nil) == (sha256 == nil), artifact != nil || !plan.useExistingRelease else {
            throw BuildError.generic("Select a verified package to update the release.")
        }
        guard try await commit(token: token, repo: repo, ref: revision, session: session) == revision else {
            throw BuildError.generic("Push the selected commit to GitHub before distributing it.")
        }
        let existing = try await release(token: token, repo: repo, tag: tag, session: session)
        let tagCommit = try await releaseTagCommit(token: token, repo: repo, tag: tag, session: session)
        guard tagCommit == nil || tagCommit == revision else {
            throw BuildError.generic("The release tag points to a different commit.")
        }

        let releaseID: Int
        if let savedReleaseID {
            guard let existing, existing.id == savedReleaseID,
                  tagCommit == revision || (existing.draft && existing.target_commitish == revision) else {
                throw BuildError.generic("The previously selected release is missing or targets a different commit.")
            }
            releaseID = savedReleaseID
        } else if plan.useExistingRelease {
            guard let existing, tagCommit == revision || (existing.draft && existing.target_commitish == revision) else {
                throw BuildError.generic("The selected release must exist and target the build commit.")
            }
            releaseID = existing.id
        } else {
            guard existing == nil else {
                throw BuildError.generic("A release already uses this tag. Review it on GitHub before using this tag again.")
            }
            releaseID = try await createRelease(token: token, repoFullName: repo, tag: tag,
                name: plan.releaseTitle ?? tag, body: plan.releaseNotes, isDraft: true,
                target: revision, session: session).id
        }
        try recordRelease(releaseID)
        let current = try await checkedRelease(token: token, repo: repo, id: releaseID, tag: tag,
                                               revision: revision, session: session)
        let assetName = artifact.map(releaseAssetName)
        var alreadyUploaded = false
        if let artifact, let assetName, let sha256 {
            if let existingAsset = try await releaseAsset(token: token, repo: repo, id: releaseID, name: assetName, session: session) {
                guard existingAsset.matches(sha256: sha256) else {
                    throw BuildError.generic("GitHub already has an asset with this filename whose bytes could not be verified. Review the existing asset on GitHub.")
                }
                alreadyUploaded = true
            } else {
                guard current.draft || plan.useExistingRelease else {
                    throw BuildError.generic("The draft is already published and its expected asset is missing. Review it on GitHub.")
                }
                try await uploadReleaseAsset(token: token, repoFullName: repo, releaseID: releaseID, fileURL: artifact,
                                             expectedSHA256: sha256, session: session)
            }
        }
        if !plan.useExistingRelease && current.draft {
            let ready = try await checkedRelease(token: token, repo: repo, id: releaseID, tag: tag,
                                                 revision: revision, session: session)
            if let assetName, let sha256,
               try await releaseAsset(token: token, repo: repo, id: releaseID, name: assetName,
                                      session: session)?.matches(sha256: sha256) != true {
                throw BuildError.generic("GitHub could not verify the saved package on this release. Review the release asset on GitHub.")
            }
            if ready.draft {
                let published = try await publishDraft(token: token, repo: repo, id: releaseID, session: session)
                guard published.id == releaseID, published.tag_name == tag, !published.draft,
                      try await releaseTagCommit(token: token, repo: repo, tag: tag, session: session) == revision else {
                    throw BuildError.generic("GitHub returned a release or tag that could not be verified after publication. Review the release on GitHub.")
                }
            }
        }
        if plan.useExistingRelease {
            if !alreadyUploaded {
                _ = try await checkedRelease(token: token, repo: repo, id: releaseID, tag: tag,
                                             revision: revision, session: session)
            }
            return alreadyUploaded ? "Verified the existing asset on release \(tag)." : "Uploaded to release \(tag)."
        }
        return artifact == nil ? "Published release \(tag)." : "Published release \(tag) with the artifact."
    }

    private static func checkedRelease(token: String, repo: String, id: Int, tag: String, revision: String,
                                       session: URLSession) async throws -> Release {
        let data = try await get("/repos/\(repo)/releases/\(id)", token: token, session: session)
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard release.id == id, release.tag_name == tag else {
            throw BuildError.generic("The release changed during delivery. Review its tag on GitHub.")
        }
        let commit = try await releaseTagCommit(token: token, repo: repo, tag: tag, session: session)
        guard commit == revision || (commit == nil && release.draft && release.target_commitish == revision) else {
            throw BuildError.generic("The release tag or draft target no longer matches the build commit.")
        }
        return release
    }

    private struct GitObjectReference: Decodable {
        var type: String
        var sha: String
    }

    private static func releaseTagCommit(token: String, repo: String, tag: String, session: URLSession) async throws -> String? {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")
        let parts = tag.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".lock") }),
              !tag.hasSuffix("."), !tag.contains(".."), !tag.contains("@{"),
              !tag.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || " ~^:?*[\\".unicodeScalars.contains($0) }) else {
            throw BuildError.generic("Use a valid Git tag name.")
        }
        let encodedParts = parts.compactMap { $0.addingPercentEncoding(withAllowedCharacters: allowed) }
        guard encodedParts.count == parts.count else { throw BuildError.generic("Could not encode the Git tag name.") }
        let encoded = encodedParts.joined(separator: "/")
        let data: Data
        do {
            data = try await get("/repos/\(repo)/git/ref/tags/\(encoded)", token: token, session: session)
        } catch GitHubAPIError.http(404, _) { return nil }
        struct Ref: Decodable { var ref: String; var object: GitObjectReference }
        struct AnnotatedTag: Decodable { var sha: String; var object: GitObjectReference }
        let decoder = JSONDecoder()
        let ref = try decoder.decode(Ref.self, from: data)
        guard ref.ref == "refs/tags/" + tag else {
            throw BuildError.generic("GitHub returned a different tag reference.")
        }
        var object = ref.object
        for _ in 0..<16 {
            guard object.sha.count == 40, object.sha.allSatisfy(\.isHexDigit) else { break }
            if object.type == "commit" { return object.sha }
            guard object.type == "tag" else { break }
            let data = try await get("/repos/\(repo)/git/tags/\(object.sha)", token: token, session: session)
            let tag = try decoder.decode(AnnotatedTag.self, from: data)
            guard tag.sha == object.sha else { break }
            object = tag.object
        }
        throw BuildError.generic("The GitHub tag could not be resolved to a commit.")
    }

    static func commit(token: String, repo: String, ref: String, session: URLSession = .shared) async throws -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.~"))
        guard let encoded = ref.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        do {
            let data = try await get("/repos/\(repo)/commits/\(encoded)", token: token, session: session)
            struct Commit: Decodable { var sha: String }
            return try JSONDecoder().decode(Commit.self, from: data).sha
        } catch GitHubAPIError.http(404, _) { return nil }
    }

    @discardableResult
    static func publishDraft(token: String, repo: String, id: Int, session: URLSession = .shared) async throws -> Release {
        let data = try await send("PATCH", "/repos/\(repo)/releases/\(id)", token: token, json: ["draft": false], session: session)
        return try JSONDecoder().decode(Release.self, from: data)
    }

    private static func releaseAssetName(_ file: URL) -> String {
        let supported = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        let name = file.lastPathComponent.unicodeScalars.map { supported.contains($0) ? String($0) : "-" }.joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return name.isEmpty ? "artifact" : name
    }

    /// Uploads a file as a release asset.
    @MainActor
    static func uploadReleaseAsset(token: String, repoFullName: String, releaseID: Int, fileURL: URL,
                                   expectedSHA256: String? = nil, session: URLSession = .shared) async throws {
        let name = releaseAssetName(fileURL)
        try await DistributionService.withArtifactSnapshot(fileURL) { snapshot in
            let digest = try await DistributionService.sha256(snapshot)
            if let expectedSHA256, digest != expectedSHA256 {
                throw BuildError.generic("The package no longer matches the original release artifact.")
            }
            let uploaded = try await postReleaseAsset(token: token, repo: repoFullName, id: releaseID,
                                                       name: name, file: snapshot, session: session)
            guard uploaded.name == name else {
                throw BuildError.generic("GitHub returned an unexpected asset name. Review the release asset on GitHub.")
            }
            let received: ReleaseAsset?
            if uploaded.digest == nil {
                received = try await releaseAsset(token: token, repo: repoFullName, id: releaseID, name: name, session: session)
            } else {
                received = uploaded
            }
            guard received?.matches(sha256: digest) == true else {
                throw BuildError.generic("GitHub did not confirm the uploaded package checksum. Review the release asset on GitHub.")
            }
        }
    }

    private static func postReleaseAsset(token: String, repo: String, id: Int, name: String,
                                         file: URL, session: URLSession) async throws -> ReleaseAsset {
        guard var components = URLComponents(string: "\(uploadRoot)/repos/\(repo)/releases/\(id)/assets") else {
            throw GitHubAPIError.http(0, "Bad upload URL")
        }
        components.queryItems = [URLQueryItem(name: "name", value: name)]
        guard let url = components.url else { throw GitHubAPIError.http(0, "Bad upload URL") }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyHeaders(&request, token: token)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await session.upload(for: request, fromFile: file)
        try validate(response: response, data: data, token: token)
        return try JSONDecoder().decode(ReleaseAsset.self, from: data)
    }

    // MARK: - Transport

    private static func get(_ path: String, token: String, session: URLSession = .shared) async throws -> Data {
        try await send("GET", path, token: token, json: nil, session: session)
    }

    private static func send(_ method: String, _ path: String, token: String, json: [String: Any]?, session: URLSession = .shared) async throws -> Data {
        try await request(method, path, token: token, json: json, session: session).0
    }

    private static func request(_ method: String, _ path: String, token: String, json: [String: Any]?,
                                session: URLSession) async throws -> (Data, HTTPURLResponse) {
        guard !token.isEmpty else { throw GitHubAPIError.notAuthenticated }
        guard let url = URL(string: apiRoot.absoluteString + path) else {
            throw GitHubAPIError.http(0, "Bad URL \(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if method == "GET" { request.cachePolicy = .reloadIgnoringLocalCacheData }
        applyHeaders(&request, token: token)
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        let (data, response) = try await session.data(for: request)
        let http = try validate(response: response, data: data, token: token)
        return (data, http)
    }

    private static func nextPage(in response: HTTPURLResponse, after current: Int) throws -> Int? {
        guard let header = response.value(forHTTPHeaderField: "Link") else { return nil }
        for link in header.split(separator: ",") {
            let parts = link.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.dropFirst().contains(#"rel="next""#) else { continue }
            guard let address = parts.first, address.hasPrefix("<"), address.hasSuffix(">"),
                  let url = URLComponents(string: String(address.dropFirst().dropLast())),
                  url.scheme?.lowercased() == "https", url.host?.lowercased() == apiRoot.host,
                  let value = url.queryItems?.first(where: { $0.name == "page" })?.value,
                  let number = Int(value), number > current else {
                throw GitHubAPIError.http(0, "GitHub returned an invalid continuation page.")
            }
            // The caller rebuilds the request on its original GitHub endpoint.
            return number
        }
        return nil
    }

    private static func applyHeaders(_ request: inout URLRequest, token: String) {
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Buildlume", forHTTPHeaderField: "User-Agent")
    }

    @discardableResult
    private static func validate(response: URLResponse, data: Data, token: String) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw GitHubAPIError.http(0, "Unexpected response.") }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: data))
                .flatMap { ($0 as? [String: Any])?["message"] as? String }
                ?? "request failed"
            throw GitHubAPIError.http(http.statusCode, GitService.redact(message, secrets: [token]))
        }
        return http
    }
}
