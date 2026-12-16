import Foundation
import XCTest
@testable import Buildlume

private final class ReleaseURLProtocol: URLProtocol, @unchecked Sendable {
    struct Response: Sendable {
        var method: String
        var path: String
        var status: Int = 200
        var json: String
        var page: Int?
        var headers: [String: String] = [:]
        var delay: TimeInterval = 0
    }

    private final class Script: @unchecked Sendable {
        let lock = NSLock()
        var responses: [Response] = []
        var mismatches: [String] = []
    }

    private static let script = Script()

    static func configure(_ responses: [Response]) {
        script.lock.withLock {
            script.responses = responses
            script.mismatches = []
        }
    }

    static func verify() -> (Int, [String]) {
        script.lock.withLock { (script.responses.count, script.mismatches) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let page = components?.queryItems?.first { $0.name == "page" }?.value.flatMap(Int.init)
        let key = (url.host ?? "") + (components?.path ?? "")
        let method = request.httpMethod ?? ""
        let response = Self.script.lock.withLock {
            guard let expected = Self.script.responses.first, expected.method == method, expected.path == key,
                  expected.page == nil || expected.page == page else {
                Self.script.mismatches.append(method + " " + key)
                return Response(method: method, path: key, status: 500, json: "{}")
            }
            return Self.script.responses.removeFirst()
        }
        guard let http = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: response.headers) else { return }
        let deliver: @Sendable () -> Void = {
            self.client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data(response.json.utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if response.delay > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + response.delay, execute: deliver) }
        else { deliver() }
    }

    override func stopLoading() {}
}

@MainActor
final class GitHubReleaseTests: XCTestCase {
    private let revision = String(repeating: "a", count: 40)
    private let api = "api.github.com/repos/fixture/project"
    private let upload = "uploads.github.com/repos/fixture/project/releases/24/assets"
    private var tagPath: String { api + "/git/ref/tags/test/1" }
    private var assetPath: String { api + "/releases/24/assets" }
    private let token = "offline-fixture"
    private var plan: DistributionPlan {
        DistributionPlan(destinations: [.github], repository: "fixture/project", releaseTag: "test/1", expectedRevision: revision)
    }

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReleaseURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func lookup(_ release: String, tag: ReleaseURLProtocol.Response? = nil) -> [ReleaseURLProtocol.Response] {
        let sha = #"{"sha":""# + revision + #""}"#
        return [
            .init(method: "GET", path: api + "/commits/" + revision, json: sha),
            .init(method: "GET", path: api + "/releases", json: release),
            tag ?? reference(nil)
        ]
    }

    private func reference(_ commit: String?, type: String = "commit") -> ReleaseURLProtocol.Response {
        let body = commit.map { sha in "{\"ref\":\"refs/tags/test/1\",\"object\":{\"type\":\"\(type)\",\"sha\":\"\(sha)\"}}" } ?? "{}"
        return .init(method: "GET", path: tagPath, status: commit == nil ? 404 : 200, json: body)
    }

    private func releaseObject(draft: Bool = true) -> String {
        "{\"id\":24,\"tag_name\":\"test/1\",\"draft\":\(draft),\"target_commitish\":\"\(revision)\"}"
    }

    private func knownRelease(draft: Bool = true) -> String {
        "[\(releaseObject(draft: draft))]"
    }

    private func readRelease(draft: Bool = true) -> ReleaseURLProtocol.Response {
        .init(method: "GET", path: api + "/releases/24", json: releaseObject(draft: draft))
    }

    private func asset(digest: String?) -> String {
        let digestField = digest.map { "\"sha256:\($0)\"" } ?? "null"
        return "{\"name\":\"Sample.dmg\",\"state\":\"uploaded\",\"digest\":\(digestField)}"
    }

    private func readAsset(digest: String) -> ReleaseURLProtocol.Response {
        .init(method: "GET", path: assetPath, json: "[\(asset(digest: digest))]")
    }

    private func file() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let artifact = directory.appendingPathComponent("Sample.dmg")
        try Data("release bytes".utf8).write(to: artifact)
        return artifact
    }

    private func assertRequestsFinished(file: StaticString = #filePath, line: UInt = #line) {
        let (remaining, unexpected) = ReleaseURLProtocol.verify()
        XCTAssertEqual(remaining, 0, file: file, line: line)
        XCTAssertTrue(unexpected.isEmpty, "Unexpected requests reached the offline stub: \(unexpected)", file: file, line: line)
    }

    func testExplicitSignOutPersistsUntilTheUserSignsInAgain() async throws {
        AppPaths.ensureDirectories()
        let settings = SettingsStore()
        let previous = settings.settings
        defer { settings.settings = previous }
        settings.settings.restoreGitHubSession = true
        let transport = session()
        defer { transport.invalidateAndCancel() }
        var removed = false
        let store = GitHubStore(settings: settings, session: transport, storedToken: { self.token },
                                persistToken: { token in removed = token == nil; return true })
        ReleaseURLProtocol.configure([
            .init(method: "GET", path: "api.github.com/user", json: #"{"login":"first-fixture"}"#)
        ])
        await store.restore()
        XCTAssertEqual(store.connection.user?.login, "first-fixture")
        let originalSession = store.sessionID
        store.signOut()
        XCTAssertTrue(removed)
        XCTAssertNotEqual(store.sessionID, originalSession)
        XCTAssertFalse(SettingsStore().settings.restoreGitHubSession)
        assertRequestsFinished()

        var loadedStoredCredential = false
        var cliRequests = 0
        var explicitlySaved = false
        let reopened = GitHubStore(settings: SettingsStore(), session: transport, storedToken: {
            loadedStoredCredential = true
            return self.token
        }, cliToken: {
            cliRequests += 1
            return "second-offline-fixture"
        }, persistToken: { token in
            explicitlySaved = token != nil
            return true
        })
        ReleaseURLProtocol.configure([])
        await reopened.restore()
        XCTAssertEqual(reopened.connection, .signedOut)
        XCTAssertFalse(loadedStoredCredential)
        XCTAssertEqual(cliRequests, 0)
        assertRequestsFinished()

        ReleaseURLProtocol.configure([
            .init(method: "GET", path: "api.github.com/user", json: #"{"login":"second-fixture"}"#)
        ])
        await reopened.signInWithGitHubCLI()
        XCTAssertEqual(reopened.connection.user?.login, "second-fixture")
        XCTAssertEqual(cliRequests, 1)
        XCTAssertTrue(explicitlySaved)
        XCTAssertTrue(SettingsStore().settings.restoreGitHubSession)
        assertRequestsFinished()
    }

    func testSignOutInvalidatesAnInFlightCredentialCheck() async throws {
        let transport = session()
        defer { transport.invalidateAndCancel() }
        var storedAfterSignOut = false
        let store = GitHubStore(session: transport, storedToken: { self.token },
                                cliToken: { XCTFail("The signed-out session must not try CLI credentials."); return nil },
                                persistToken: { token in storedAfterSignOut = token != nil; return true })
        ReleaseURLProtocol.configure([
            .init(method: "GET", path: "api.github.com/user", json: #"{"login":"late-fixture"}"#, delay: 0.25)
        ])
        let restoring = Task { await store.restore() }
        let deadline = Date().addingTimeInterval(1)
        while ReleaseURLProtocol.verify().0 != 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(ReleaseURLProtocol.verify().0, 0)
        store.signOut()
        let signedOutSession = store.sessionID
        await restoring.value
        XCTAssertEqual(store.connection, .signedOut)
        XCTAssertEqual(store.sessionID, signedOutSession)
        XCTAssertFalse(storedAfterSignOut)
        XCTAssertTrue(store.repositories.isEmpty)
        assertRequestsFinished()
    }

    func testRepositoryAndReleasePagesPreserveItemsWhenARequestFails() async throws {
        let transport = session()
        defer { transport.invalidateAndCancel() }
        let store = GitHubStore(session: transport, storedToken: { self.token })
        let repoPath = "api.github.com/user/repos"
        let releasePath = api + "/releases"
        let secondRelease = #"{"id":25,"tag_name":"test/2","draft":true,"target_commitish":"main"}"#
        let editedRelease = #"{"id":25,"tag_name":"test/2","draft":true,"target_commitish":"main","name":"Renamed"}"#
        let repoNext = ["Link": #"<https://api.github.com/user/repos?page=2>; rel="next""#]
        let releaseNext = ["Link": #"<https://api.github.com/repositories/17/releases?page=2>; rel="next""#]
        ReleaseURLProtocol.configure([
            .init(method: "GET", path: "api.github.com/user", json: #"{"login":"fixture"}"#),
            .init(method: "GET", path: repoPath, json: #"[{"id":17,"full_name":"fixture/project"}]"#, page: 1, headers: repoNext),
            .init(method: "GET", path: repoPath, status: 503, json: #"{"message":"Try again"}"#, page: 2),
            .init(method: "GET", path: repoPath,
                  json: #"[{"id":17,"full_name":"fixture/project"},{"id":18,"full_name":"fixture/second"}]"#, page: 2),
            .init(method: "GET", path: api + "/actions/runs", json: #"{"workflow_runs":[]}"#),
            .init(method: "GET", path: releasePath, json: knownRelease(), page: 1, headers: releaseNext),
            .init(method: "GET", path: releasePath, status: 503, json: #"{"message":"Try again"}"#, page: 2),
            .init(method: "GET", path: releasePath, json: "[\(releaseObject()),\(secondRelease)]", page: 2),
            .init(method: "PATCH", path: releasePath + "/25", json: editedRelease)
        ])
        await store.restore()
        XCTAssertTrue(store.connection.isSignedIn)
        await store.loadRepositories()
        XCTAssertEqual(store.repositories.map(\.id), [17])
        XCTAssertTrue(store.hasMoreRepositories)
        await store.loadRepositories(more: true)
        XCTAssertEqual(store.repositories.map(\.id), [17])
        XCTAssertTrue(store.hasMoreRepositories)
        XCTAssertNotNil(store.lastError)
        await store.loadRepositories(more: true)
        XCTAssertEqual(store.repositories.map(\.id), [17, 18])
        XCTAssertFalse(store.hasMoreRepositories)

        let checkout = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: checkout) }
        _ = try await ShellRunner.collect(command: "/usr/bin/git", arguments: ["init", "-b", "main"], cwd: checkout)
        _ = try await ShellRunner.collect(command: "/usr/bin/git",
            arguments: ["remote", "add", "origin", "https://github.com/fixture/project.git"], cwd: checkout)
        let project = Project(name: "Fixture", path: checkout.appendingPathComponent("Fixture.xcodeproj").path, isWorkspace: false)
        await store.refreshStatus(for: project)
        await store.refreshReleases()
        XCTAssertEqual(store.releases.map(\.id), [24])
        XCTAssertTrue(store.hasMoreReleases)
        await store.refreshReleases(more: true)
        XCTAssertEqual(store.releases.map(\.id), [24])
        XCTAssertTrue(store.hasMoreReleases)
        await store.refreshReleases(more: true)
        XCTAssertEqual(store.releases.map(\.id), [24, 25])
        XCTAssertFalse(store.hasMoreReleases)
        let release = try XCTUnwrap(store.releases.last)
        try await store.updateRelease(release, repository: "fixture/project", name: "Renamed", notes: "", publish: false)
        XCTAssertEqual(store.releases.map(\.id), [24, 25])
        XCTAssertEqual(store.releases.last?.name, "Renamed")
        assertRequestsFinished()
    }

    func testTagLookupChecksAShortPageAndRejectsAnUntrustedContinuation() async throws {
        let transport = session()
        defer { transport.invalidateAndCancel() }
        let link = ["Link": #"<https://api.github.com/repositories/17/releases?page=2>; rel="next""#]
        ReleaseURLProtocol.configure([
            .init(method: "GET", path: api + "/releases", json: "[]", page: 1, headers: link),
            .init(method: "GET", path: api + "/releases", json: knownRelease(), page: 2)
        ])
        let release = try await GitHubService.release(token: token, repo: "fixture/project", tag: "test/1", session: transport)
        XCTAssertEqual(release?.id, 24)
        assertRequestsFinished()

        ReleaseURLProtocol.configure([
            .init(method: "GET", path: api + "/releases", json: "[]", page: 1,
                  headers: ["Link": #"<https://example.invalid/releases?page=2>; rel="next""#])
        ])
        do {
            _ = try await GitHubService.release(token: token, repo: "fixture/project", tag: "test/1", session: transport)
            XCTFail("An invalid next page must stop release lookup.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("invalid continuation"))
        }
        assertRequestsFinished()
    }

    func testMetadataOnlyReleaseUsesVerifiedDraftWithoutAssetRequests() async throws {
        let transport = session()
        defer { transport.invalidateAndCancel() }
        ReleaseURLProtocol.configure(lookup("[]") + [
            .init(method: "POST", path: api + "/releases", status: 201, json: #"{"id":24}"#),
            readRelease(), reference(nil),
            readRelease(), reference(nil),
            .init(method: "PATCH", path: api + "/releases/24", json: releaseObject(draft: false)),
            reference(revision)
        ])
        var saved: Int?
        let result = try await GitHubService.deliverRelease(plan, token: token, artifact: nil, sha256: nil,
                                                             savedReleaseID: nil, session: transport) { saved = $0 }
        XCTAssertEqual(saved, 24)
        XCTAssertEqual(result, "Published release test/1.")
        assertRequestsFinished()
    }

    func testReleaseWithoutAssetRefusesTagAtDifferentCommitBeforeWriting() async throws {
        let transport = session()
        defer { transport.invalidateAndCancel() }
        ReleaseURLProtocol.configure(lookup("[]", tag: reference(String(repeating: "b", count: 40))))
        do {
            _ = try await GitHubService.deliverRelease(plan, token: token, artifact: nil, sha256: nil,
                                                       savedReleaseID: nil, session: transport) { _ in
                XCTFail("A different tag commit must block writing any draft.")
            }
            XCTFail("Expected a tag conflict.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("tag points to a different commit"))
        }
        assertRequestsFinished()
    }

    func testUploadedAssetSurvivesInterruptedPublicationAndIsReused() async throws {
        let artifact = try file()
        let sha256 = try await DistributionService.sha256(artifact)
        let transport = session()
        defer { transport.invalidateAndCancel() }
        ReleaseURLProtocol.configure(lookup("[]") + [
            .init(method: "POST", path: api + "/releases", status: 201, json: #"{"id":24}"#),
            readRelease(), reference(nil),
            .init(method: "GET", path: assetPath, json: "[]"),
            .init(method: "POST", path: upload, status: 201, json: asset(digest: sha256)),
            readRelease(), reference(nil),
            readAsset(digest: sha256),
            .init(method: "PATCH", path: api + "/releases/24", status: 503, json: #"{"message":"Try again"}"#)
        ])
        var saved: Int?
        do {
            _ = try await GitHubService.deliverRelease(plan, token: token, artifact: artifact, sha256: sha256,
                savedReleaseID: nil, session: transport) { saved = $0 }
            XCTFail("The stub refused to publish the draft.")
        } catch GitHubAPIError.http(let status, _) { XCTAssertEqual(status, 503) }
        XCTAssertEqual(saved, 24)
        assertRequestsFinished()

        ReleaseURLProtocol.configure(lookup(knownRelease()) + [
            readRelease(), reference(nil),
            readAsset(digest: sha256),
            readRelease(), reference(nil),
            readAsset(digest: sha256),
            .init(method: "PATCH", path: api + "/releases/24", json: releaseObject(draft: false)),
            reference(revision)
        ])
        let result = try await GitHubService.deliverRelease(plan, token: token, artifact: artifact, sha256: sha256,
            savedReleaseID: saved, session: transport) { XCTAssertEqual($0, 24) }
        XCTAssertEqual(result, "Published release test/1 with the artifact.")
        assertRequestsFinished()
    }

    func testQueuedPackageKeepsLocalDeliveryWhenGitHubUploadFailsAndRetriesOnlyRelease() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("release-queue-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let checkout = root.appendingPathComponent("Sample", isDirectory: true)
        let sources = checkout.appendingPathComponent("Sources/Sample", isDirectory: true)
        let local = root.appendingPathComponent("Local", isDirectory: true)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try """
        // swift-tools-version: 5.9
        import PackageDescription
        let package = Package(name: "Sample", targets: [.executableTarget(name: "Sample")])
        """.write(to: checkout.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        try #"print("Buildlume release test")"#.write(to: sources.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
        try ".build/\n.swiftpm/\n".write(to: checkout.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        let commit = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                      "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit"]
        for arguments in [
            ["init", "-b", "main"],
            ["add", "--", "Package.swift", ".gitignore", "Sources"],
            commit + ["-m", "Build fixture"],
            ["remote", "add", "origin", "https://github.com/fixture/project.git"]
        ] {
            _ = try await ShellRunner.collect(command: "/usr/bin/git", arguments: arguments, cwd: checkout)
        }

        let buildRevision = try await GitService.revision(at: checkout)
        func responses(_ template: [ReleaseURLProtocol.Response], assetName: String = "Sample.dmg") -> [ReleaseURLProtocol.Response] {
            template.map { response in
                var response = response
                response.path = response.path.replacingOccurrences(of: revision, with: buildRevision)
                response.json = response.json.replacingOccurrences(of: revision, with: buildRevision)
                    .replacingOccurrences(of: "Sample.dmg", with: assetName)
                return response
            }
        }
        let transport = session()
        defer { transport.invalidateAndCancel() }
        let model = AppModel(github: GitHubStore(session: transport, storedToken: { self.token }))
        model.settings.settings.notifyOnBuildComplete = false
        model.buildQueue.start(poll: false)
        XCTAssertTrue(model.buildQueue.ownsWorker)
        var releasePlan = plan
        releasePlan.expectedRevision = buildRevision
        var buildPlan = releasePlan
        buildPlan.destinations = [.github, .local]
        buildPlan.folders = [.local: local.path]
        let request = BuildRequest(projectPath: checkout.path, scheme: "Sample", outputDirectory: root.appendingPathComponent("Builds").path,
                                   destination: .macOS, exportFormat: .appZip, distribution: buildPlan)
        ReleaseURLProtocol.configure(responses(lookup("[]") + [
            .init(method: "POST", path: api + "/releases", status: 201, json: #"{"id":24}"#),
            readRelease(), reference(nil),
            .init(method: "GET", path: assetPath, json: "[]"),
            .init(method: "POST", path: upload, status: 503, json: #"{"message":"Fixture upload unavailable"}"#)
        ]))
        func finished(_ request: BuildRequest) async throws -> QueuedBuild {
            try model.submitWorkflow(request)
            let deadline = Date().addingTimeInterval(60)
            while Date() < deadline {
                model.buildQueue.tick()
                if let job = model.buildQueue.state.jobs.first(where: { $0.id == request.id }),
                   !["queued", "running"].contains(job.state) { return job }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw BuildError.generic("The release fixture did not finish.")
        }

        let build = try await finished(request)
        XCTAssertEqual(build.state, "succeeded", build.error ?? "")
        XCTAssertEqual(build.buildPhase, "succeeded")
        XCTAssertEqual(build.packagePhase, "succeeded")
        XCTAssertEqual(build.remoteReleaseID, 24)
        let digest = try XCTUnwrap(build.packageSHA256)
        XCTAssertEqual(build.releaseArtifactSHA256, digest)
        let record = try XCTUnwrap(model.history.builds.first { $0.requestID == request.id })
        let projectID = try XCTUnwrap(build.project?.id)
        let source = try record.verifiedReleaseArtifact(for: projectID, plan: releasePlan)
        XCTAssertEqual(source.checkout.revision, buildRevision)
        XCTAssertEqual(source.sha256, digest)
        var differentCommit = releasePlan
        differentCommit.expectedRevision = String(repeating: "b", count: 40)
        XCTAssertThrowsError(try record.verifiedReleaseArtifact(for: projectID, plan: differentCommit))
        var differentRepository = releasePlan
        differentRepository.repository = "fixture/different"
        XCTAssertThrowsError(try record.verifiedReleaseArtifact(for: projectID, plan: differentRepository))
        var legacy = record
        legacy.releaseArtifact = nil
        let decoded = try JSONDecoder().decode(BuildRecord.self, from: JSONEncoder().encode(legacy))
        XCTAssertEqual(decoded.outputURL, record.outputURL)
        XCTAssertNil(decoded.releaseArtifact)
        XCTAssertThrowsError(try decoded.verifiedReleaseArtifact(for: projectID, plan: releasePlan))
        let replaced = root.appendingPathComponent("Replaced.zip")
        try Data("The file was replaced.".utf8).write(to: replaced)
        do {
            try await source.withVerifiedPackage(at: replaced) { _ in
                XCTFail("A replaced package must stop before the upload closure.")
            }
            XCTFail("Expected the saved digest to reject the replaced package.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no longer matches"))
        }
        XCTAssertEqual(build.retryableDestinations, [.github])
        let artifact = URL(fileURLWithPath: try XCTUnwrap(build.artifactPath))
        let uploaded = try XCTUnwrap(build.delivery?.first { $0.destination == .github })
        XCTAssertEqual(uploaded.state, "failed")
        XCTAssertTrue(uploaded.detail.contains("503"))
        let copy = try XCTUnwrap(build.delivery?.first { $0.destination == .local })
        XCTAssertEqual(copy.state, "succeeded")
        let copyURL = URL(fileURLWithPath: try XCTUnwrap(copy.copiedPath))
        XCTAssertEqual(try Data(contentsOf: copyURL), try Data(contentsOf: artifact))
        assertRequestsFinished()

        let stateURL = AppPaths.supportURL.appendingPathComponent("Queue/state.json")
        let stored = try JSONDecoder().decode(BuildQueueState.self, from: Data(contentsOf: stateURL))
        XCTAssertEqual(stored.jobs.first { $0.id == request.id }?.remoteReleaseID, 24)
        XCTAssertEqual(stored.jobs.first { $0.id == request.id }?.releaseArtifactSHA256, digest)
        _ = try await ShellRunner.collect(command: "/usr/bin/git",
            arguments: commit + ["--allow-empty", "-m", "Advance the checkout"], cwd: checkout)
        let newCheckout = try await GitService.revision(at: checkout)
        XCTAssertNotEqual(newCheckout, buildRevision)
        XCTAssertEqual(try record.verifiedReleaseArtifact(for: projectID, plan: releasePlan).checkout.revision, buildRevision)
        let name = artifact.lastPathComponent
        ReleaseURLProtocol.configure(responses(lookup(knownRelease()) + [
            readRelease(), reference(nil),
            .init(method: "GET", path: assetPath, json: "[]"),
            .init(method: "POST", path: upload, status: 201, json: asset(digest: digest)),
            readRelease(), reference(nil), readAsset(digest: digest),
            .init(method: "PATCH", path: api + "/releases/24", json: releaseObject(draft: false)),
            reference(revision)
        ], assetName: name))
        let retry = BuildRequest(action: "retry-delivery", projectId: try XCTUnwrap(build.project?.id),
                                 targetId: request.id, distribution: releasePlan)
        let recovered = try await finished(retry)
        XCTAssertEqual(recovered.state, "succeeded", recovered.error ?? "")
        XCTAssertEqual(recovered.artifactPath, artifact.path)
        XCTAssertEqual(recovered.remoteReleaseID, 24)
        XCTAssertEqual(recovered.delivery?.map(\.destination), [.github])
        XCTAssertEqual(recovered.delivery?.first?.state, "succeeded")
        XCTAssertEqual(model.history.builds.filter { $0.requestID == retry.id }.count, 0)
        let copyDigest = try await DistributionService.sha256(copyURL)
        XCTAssertEqual(copyDigest, digest)
        var duplicate = retry
        duplicate.id = UUID()
        XCTAssertThrowsError(try model.submitWorkflow(duplicate))
        XCTAssertEqual(model.buildQueue.state.jobs.first { $0.id == duplicate.id }?.state, "rejected")
        assertRequestsFinished()
    }

    func testRetryPreservesConflictingAssetWithoutUploadOrPublish() async throws {
        let artifact = try file()
        let sha256 = try await DistributionService.sha256(artifact)
        let transport = session()
        defer { transport.invalidateAndCancel() }
        ReleaseURLProtocol.configure(lookup(knownRelease()) + [
            readRelease(), reference(nil),
            readAsset(digest: "unrelated")
        ])
        do {
            _ = try await GitHubService.deliverRelease(plan, token: token, artifact: artifact, sha256: sha256,
                savedReleaseID: 24, session: transport) { XCTAssertEqual($0, 24) }
            XCTFail("An unrelated remote asset must block the retry.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("could not be verified"))
        }
        assertRequestsFinished()
    }

    func testTagMovedAfterUploadLeavesDraftUnpublished() async throws {
        let artifact = try file()
        let sha256 = try await DistributionService.sha256(artifact)
        let transport = session()
        defer { transport.invalidateAndCancel() }
        let differentCommit = String(repeating: "b", count: 40)
        ReleaseURLProtocol.configure(lookup("[]") + [
            .init(method: "POST", path: api + "/releases", status: 201, json: #"{"id":24}"#),
            readRelease(), reference(nil),
            .init(method: "GET", path: assetPath, json: "[]"),
            .init(method: "POST", path: upload, status: 201, json: asset(digest: sha256)),
            readRelease(), reference(differentCommit)
        ])
        do {
            _ = try await GitHubService.deliverRelease(plan, token: token, artifact: artifact, sha256: sha256,
                savedReleaseID: nil, session: transport) { XCTAssertEqual($0, 24) }
            XCTFail("A moved tag must block publication.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no longer matches"))
        }
        assertRequestsFinished()
    }

    func testExistingReleaseResolvesAnAnnotatedTagToTheBuildRevision() async throws {
        let artifact = try file()
        let sha256 = try await DistributionService.sha256(artifact)
        let transport = session()
        defer { transport.invalidateAndCancel() }
        var plan = plan
        plan.useExistingRelease = true
        let annotated = String(repeating: "b", count: 40)
        let tagObject = ReleaseURLProtocol.Response(method: "GET", path: api + "/git/tags/" + annotated,
            json: "{\"sha\":\"\(annotated)\",\"object\":{\"type\":\"commit\",\"sha\":\"\(revision)\"}}")
        ReleaseURLProtocol.configure(lookup(knownRelease(draft: false), tag: reference(annotated, type: "tag")) + [
            tagObject,
            readRelease(draft: false), reference(annotated, type: "tag"), tagObject,
            readAsset(digest: sha256)
        ])
        let result = try await GitHubService.deliverRelease(plan, token: token, artifact: artifact, sha256: sha256,
            savedReleaseID: nil, session: transport) { XCTAssertEqual($0, 24) }
        XCTAssertEqual(result, "Verified the existing asset on release test/1.")
        assertRequestsFinished()
    }

    func testPublicationIsReportedOnlyWhenTheResultingTagMatches() async throws {
        let artifact = try file()
        let sha256 = try await DistributionService.sha256(artifact)
        let transport = session()
        defer { transport.invalidateAndCancel() }
        ReleaseURLProtocol.configure(lookup(knownRelease()) + [
            readRelease(), reference(nil),
            readAsset(digest: sha256),
            readRelease(), reference(nil),
            readAsset(digest: sha256),
            .init(method: "PATCH", path: api + "/releases/24", json: releaseObject(draft: false)),
            reference(String(repeating: "b", count: 40))
        ])
        do {
            _ = try await GitHubService.deliverRelease(plan, token: token, artifact: artifact, sha256: sha256,
                savedReleaseID: 24, session: transport) { XCTAssertEqual($0, 24) }
            XCTFail("Publication success requires verifying the resulting tag.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("after publication"))
        }
        assertRequestsFinished()
    }

    func testUploadChecksAssetListWhenResponseOmitsDigest() async throws {
        let artifact = try file()
        let digest = try await DistributionService.sha256(artifact)
        let transport = session()
        defer { transport.invalidateAndCancel() }
        ReleaseURLProtocol.configure([
            .init(method: "POST", path: upload, status: 201, json: asset(digest: nil)),
            readAsset(digest: digest)
        ])
        try await GitHubService.uploadReleaseAsset(token: token, repoFullName: "fixture/project", releaseID: 24,
                                                   fileURL: artifact, expectedSHA256: digest, session: transport)
        assertRequestsFinished()
    }

    func testUploadWithDifferentServerDigestLeavesDraftUnpublished() async throws {
        let artifact = try file()
        let digest = try await DistributionService.sha256(artifact)
        let transport = session()
        defer { transport.invalidateAndCancel() }
        ReleaseURLProtocol.configure(lookup("[]") + [
            .init(method: "POST", path: api + "/releases", status: 201, json: #"{"id":24}"#),
            readRelease(), reference(nil),
            .init(method: "GET", path: assetPath, json: "[]"),
            .init(method: "POST", path: upload, status: 201, json: asset(digest: "unrelated"))
        ])
        do {
            _ = try await GitHubService.deliverRelease(plan, token: token, artifact: artifact, sha256: digest,
                savedReleaseID: nil, session: transport) { XCTAssertEqual($0, 24) }
            XCTFail("A mismatched server checksum must block publication.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("uploaded package checksum"))
        }
        assertRequestsFinished()
    }

    func testPublicationStopsIfAnAssetChangesOnTheDraft() async throws {
        let artifact = try file()
        let digest = try await DistributionService.sha256(artifact)
        let transport = session()
        defer { transport.invalidateAndCancel() }
        ReleaseURLProtocol.configure(lookup(knownRelease()) + [
            readRelease(), reference(nil), readAsset(digest: digest),
            readRelease(), reference(nil), readAsset(digest: "unrelated")
        ])
        do {
            _ = try await GitHubService.deliverRelease(plan, token: token, artifact: artifact, sha256: digest,
                savedReleaseID: 24, session: transport) { XCTAssertEqual($0, 24) }
            XCTFail("Publication must stop when the previously verified asset changes.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("could not verify the saved package"))
        }
        assertRequestsFinished()
    }

    func testChangedPackageStopsBeforeUpload() async throws {
        let artifact = try file()
        let digest = try await DistributionService.sha256(artifact)
        try Data("replaced package".utf8).write(to: artifact, options: .atomic)
        let transport = session()
        defer { transport.invalidateAndCancel() }
        ReleaseURLProtocol.configure([])
        do {
            try await GitHubService.uploadReleaseAsset(token: token, repoFullName: "fixture/project", releaseID: 24,
                                                       fileURL: artifact, expectedSHA256: digest, session: transport)
            XCTFail("A changed local package must stop before transfer.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no longer matches"))
        }
        assertRequestsFinished()
    }

    func testMissingSavedReleaseDoesNotCreateReplacement() async throws {
        let artifact = try file()
        let sha256 = try await DistributionService.sha256(artifact)
        let transport = session()
        defer { transport.invalidateAndCancel() }
        ReleaseURLProtocol.configure(lookup("[]"))
        do {
            _ = try await GitHubService.deliverRelease(plan, token: token, artifact: artifact, sha256: sha256,
                savedReleaseID: 24, session: transport) { _ in XCTFail("No release should be recorded.") }
            XCTFail("An independently removed release must stay removed.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("previously selected release"))
        }
        assertRequestsFinished()
    }
}
