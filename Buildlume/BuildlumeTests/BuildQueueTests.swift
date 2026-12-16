import AppKit
import Combine
import Darwin
import XCTest
@testable import Buildlume

@MainActor
final class BuildQueueTests: XCTestCase {
    private func fixture() throws -> (URL, BuildQueue) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let queue = BuildQueue(directory: root)
        queue.resolve = { request in
            (Project(name: request.scheme ?? "Fixture", path: "/tmp/Fixture.xcodeproj", isWorkspace: false), AppSettings())
        }
        queue.start(poll: false)
        XCTAssertNil(queue.lastError)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, queue)
    }

    func testRefreshICloudUploadKeepsCompletedCopyAndIgnoresOlderSamples() throws {
        let (root, queue) = try fixture()
        queue.run = { _ in }
        let request = BuildRequest()
        try queue.submit(request)
        queue.tick()
        queue.recordDelivery(.init(destination: .iCloud, state: "succeeded", detail: "Legacy copy"))
        queue.complete(state: "succeeded")
        let newest = ICloudUpload(status: .uploaded, checkedAt: Date(timeIntervalSince1970: 101))
        try queue.updateICloudUpload(newest, jobID: request.id)
        let older = ICloudUpload(status: .uploading, checkedAt: Date(timeIntervalSince1970: 100))
        try queue.updateICloudUpload(older, jobID: request.id)
        let unavailable = Date(timeIntervalSince1970: 103)
        try queue.updateICloudUpload(ICloudUpload(status: .unconfirmed, checkedAt: unavailable, unavailableAt: unavailable),
                                     jobID: request.id)
        let late = ICloudUpload(status: .pending, checkedAt: Date(timeIntervalSince1970: 102))
        try queue.updateICloudUpload(late, jobID: request.id)
        let data = try Data(contentsOf: root.appendingPathComponent("state.json"))
        let persisted = try JSONDecoder().decode(BuildQueueState.self, from: data)
        XCTAssertEqual(persisted.jobs.first?.state, "succeeded")
        XCTAssertEqual(persisted.jobs.first?.delivery?.first?.state, "succeeded")
        let afterUnavailability = try XCTUnwrap(persisted.jobs.first?.delivery?.first?.iCloudUpload)
        XCTAssertEqual(afterUnavailability.status, .uploaded)
        XCTAssertEqual(afterUnavailability.checkedAt, newest.checkedAt)
        XCTAssertEqual(afterUnavailability.unavailableAt, unavailable)
        let missing = ICloudUpload(status: .missing, checkedAt: Date(timeIntervalSince1970: 104))
        XCTAssertEqual(try queue.updateICloudUpload(missing, jobID: request.id), missing)
        XCTAssertEqual(queue.state.jobs.first?.delivery?.first?.state, "succeeded")
    }

    func testDeviceRetryKeepsOriginalDeviceAndPackageChecksum() throws {
        let (root, queue) = try fixture()
        let package = root.appendingPathComponent("Fixture.ipa")
        try Data("fixture".utf8).write(to: package)
        let first = BuildRequest(distribution: DistributionPlan(destinations: [.device], deviceID: "fixture-phone"))
        queue.run = { _ in }
        try queue.submit(first)
        queue.tick()
        let projectID = try XCTUnwrap(queue.state.jobs.first?.project?.id)
        queue.recordPhases(build: "succeeded", package: "succeeded", artifactPath: package.path)
        try queue.recordDeviceArtifact(sha256: "saved-checksum")
        queue.recordDelivery(.init(destination: .device, state: "failed", detail: "Device disconnected"))
        queue.complete(state: "succeeded", artifactPath: package.path)
        XCTAssertEqual(queue.state.jobs.first?.retryableDestinations, [.device])

        try queue.submit(BuildRequest(action: "retry-delivery", projectId: projectID, targetId: first.id,
            distribution: DistributionPlan(destinations: [.device], deviceID: "other-fixture")))
        queue.tick()
        XCTAssertEqual(queue.state.jobs.last?.state, "rejected")
        try queue.submit(BuildRequest(action: "retry-delivery", projectId: projectID, targetId: first.id,
            distribution: DistributionPlan(destinations: [.device], deviceID: "fixture-phone", deviceInstallPolicy: .allowUpdate)))
        queue.tick()
        XCTAssertEqual(queue.state.jobs.last?.state, "rejected")
        XCTAssertTrue(queue.state.jobs.last?.error?.contains("original installation policy") == true)
        try queue.submit(BuildRequest(action: "retry-delivery", projectId: projectID, targetId: first.id,
            distribution: DistributionPlan(destinations: [.device], deviceID: "fixture-phone")))
        queue.tick()
        XCTAssertEqual(queue.state.jobs.last?.state, "running")
        XCTAssertEqual(queue.state.jobs.last?.deviceArtifactSHA256, "saved-checksum")
        XCTAssertEqual(queue.state.jobs.last?.artifactPath, package.path)
    }

    func testSerialDispatchPersistsBeforeRunAndContinuesAfterFailure() throws {
        let (root, queue) = try fixture()
        var launched: [UUID] = []
        queue.run = { job in
            let saved = try? JSONDecoder().decode(BuildQueueState.self,
                from: Data(contentsOf: root.appendingPathComponent("state.json")))
            XCTAssertEqual(saved?.jobs.first(where: { $0.id == job.id })?.state, "running")
            launched.append(job.id)
        }
        let first = BuildRequest(scheme: "One")
        let second = BuildRequest(scheme: "Two")
        try queue.submit(first)
        queue.tick()
        try queue.submit(second)
        queue.tick()
        XCTAssertEqual(launched, [first.id])
        XCTAssertEqual(queue.pendingCount, 1)
        queue.complete(state: "failed", error: "Build failed")
        queue.tick()
        XCTAssertEqual(launched, [first.id, second.id])
        queue.complete(state: "succeeded", artifactPath: "/tmp/Two.ipa")
        XCTAssertEqual(queue.state.jobs.last?.artifactPath, "/tmp/Two.ipa")
    }

    func testDuplicatePublicationDoesNotRepeatBuild() throws {
        let (_, queue) = try fixture()
        var runs = 0
        queue.run = { _ in runs += 1 }
        let request = BuildRequest()
        try queue.submit(request)
        queue.tick()
        queue.complete(state: "succeeded")
        try queue.submit(request)
        queue.tick()
        XCTAssertEqual(runs, 1)
        XCTAssertEqual(queue.state.jobs.count, 1)
    }

    func testSecondWorkerCannotConsumeCommands() throws {
        let (root, first) = try fixture()
        let second = BuildQueue(directory: root)
        second.start(poll: false)
        XCTAssertTrue(first.ownsWorker)
        XCTAssertFalse(second.ownsWorker)
        XCTAssertNotNil(second.lastError)
    }

    func testCrashRecoveryPausesUntilExplicitResume() throws {
        let (root, queue) = try fixture()
        let interrupted = QueuedBuild(request: BuildRequest(), state: "running")
        let pending = QueuedBuild(request: BuildRequest(),
            project: Project(name: "Pending", path: "/tmp/P.xcodeproj", isWorkspace: false), settings: AppSettings())
        let otherRoot = root.appendingPathComponent("recovery")
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        try JSONEncoder().encode(BuildQueueState(jobs: [interrupted, pending]))
            .write(to: otherRoot.appendingPathComponent("state.json"))
        let recovered = BuildQueue(directory: otherRoot)
        var runs = 0
        recovered.run = { _ in runs += 1 }
        recovered.start(poll: false)
        recovered.tick()
        XCTAssertTrue(recovered.state.paused)
        XCTAssertEqual(recovered.state.jobs[0].state, "interrupted")
        XCTAssertEqual(runs, 0)
        try recovered.submit(BuildRequest(action: "resume"))
        recovered.tick()
        XCTAssertEqual(runs, 1)
        XCTAssertTrue(queue.ownsWorker)
    }

    func testNativeQueueControlsCancelWaitingWorkAndResumeWithoutRestartingInterruptedBuild() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let interrupted = QueuedBuild(request: BuildRequest(), state: "running")
        let first = QueuedBuild(request: BuildRequest())
        let second = QueuedBuild(request: BuildRequest())
        let completed = (0..<6).map { _ in QueuedBuild(request: BuildRequest(), state: "succeeded") }
        let input = BuildQueueState(jobs: [interrupted, first, second] + completed)
        try JSONEncoder().encode(input).write(to: root.appendingPathComponent("state.json"))
        let queue = BuildQueue(directory: root)
        let model = AppModel(buildQueue: queue)
        var ran: [UUID] = []
        queue.run = { ran.append($0.id) }
        queue.start(poll: false)
        XCTAssertTrue(queue.state.paused)
        XCTAssertEqual(queue.state.requestsForInspection.prefix(3).map(\.id), [interrupted.id, first.id, second.id])
        try model.cancelBuildRequest(first.id)
        XCTAssertEqual(queue.state.jobs.first { $0.id == first.id }?.state, "cancelled")
        XCTAssertTrue(ran.isEmpty)
        XCTAssertThrowsError(try model.cancelBuildRequest(interrupted.id))
        try model.resumeBuildQueue()
        XCTAssertFalse(queue.state.paused)
        XCTAssertEqual(ran, [second.id])
        XCTAssertEqual(queue.state.jobs.first { $0.id == interrupted.id }?.state, "interrupted")
        XCTAssertTrue(queue.state.jobs.contains { $0.request.action == "resume" && $0.state == "completed" })
        queue.complete(state: "succeeded")
    }

    func testRecoveryMarksOnlyUnfinishedDistributionPhasesInterrupted() throws {
        let (root, _) = try fixture()
        for (build, package, restoredBuild, restoredPackage) in [
            ("running", "pending", "interrupted", "skipped"),
            ("succeeded", "running", "succeeded", "interrupted")
        ] {
            let directory = root.appendingPathComponent(package)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let job = QueuedBuild(request: BuildRequest(), state: "running", buildPhase: build, packagePhase: package)
            try JSONEncoder().encode(BuildQueueState(jobs: [job])).write(to: directory.appendingPathComponent("state.json"))
            let queue = BuildQueue(directory: directory)
            queue.start(poll: false)
            let recovered = try XCTUnwrap(queue.state.jobs.first)
            XCTAssertTrue(queue.state.paused)
            XCTAssertEqual(recovered.state, "interrupted")
            XCTAssertEqual(recovered.buildPhase, restoredBuild)
            XCTAssertEqual(recovered.packagePhase, restoredPackage)
        }
    }

    func testQueuedCancellationAndMalformedRequestDoNotBlockLaterWork() throws {
        let (_, queue) = try fixture()
        queue.run = { _ in }
        try queue.submit(BuildRequest())
        queue.tick()
        let pending = BuildRequest()
        try queue.submit(pending)
        queue.tick()
        try queue.submit(BuildRequest(action: "cancel", targetId: pending.id))
        let invalidID = UUID()
        try Data("broken".utf8).write(to: queue.inbox.appendingPathComponent(invalidID.uuidString + ".json"))
        queue.tick()
        XCTAssertEqual(queue.state.jobs.first(where: { $0.id == pending.id })?.state, "cancelled")
        XCTAssertEqual(queue.state.jobs.first(where: { $0.id == invalidID })?.state, "rejected")
        queue.complete(state: "failed")
        queue.tick()
        XCTAssertEqual(queue.pendingCount, 0)
    }

    func testCorruptStateFailsClosed() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        try Data("broken".utf8).write(to: url)
        let queue = BuildQueue(directory: root)
        queue.start(poll: false)
        queue.tick()
        XCTAssertNotNil(queue.lastError)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "broken")
    }

    func testPersistenceFailureDoesNotDispatch() throws {
        let (root, queue) = try fixture()
        var runs = 0
        queue.run = { _ in runs += 1 }
        try queue.submit(BuildRequest())
        let stateURL = root.appendingPathComponent("state.json")
        try FileManager.default.removeItem(at: stateURL)
        try FileManager.default.createDirectory(at: stateURL, withIntermediateDirectories: false)
        queue.tick()
        XCTAssertEqual(runs, 0)
        XCTAssertNotNil(queue.lastError)
    }

    func testSchedulerSubmitsToCLIInsteadOfLaunchingXcode() {
        let project = Project(name: "A '$ Project", path: "/tmp/A.xcodeproj", isWorkspace: false)
        let script = ScriptGenerator.generateScheduledBuildScript(for: project)
        XCTAssertTrue(script.contains("enqueue --project-id"))
        XCTAssertTrue(script.contains(project.id.uuidString))
        XCTAssertTrue(script.contains("--install-on-device"))
        XCTAssertFalse(script.contains("/usr/bin/xcodebuild"))
    }
    func testGeneratedSchedulerScriptSubmitsThroughTheBundledCLI() async throws {
        // Hosted tests use an isolated Application Support location.
        AppPaths.ensureDirectories()
        let cli = try XCTUnwrap(Bundle.main.url(forResource: "iosbuild", withExtension: "py"))
        try Data(contentsOf: cli).write(to: AppPaths.supportURL.appendingPathComponent("iosbuild.py"), options: .atomic)
        let project = Project(name: "Schedule fixture", path: "/tmp/Schedule.xcodeproj", isWorkspace: false)
        let script = ScriptGenerator.generateScheduledBuildScript(for: project, launchApp: false)
        let output = try await ShellRunner.collect(command: "/bin/sh", arguments: ["-c", script])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.joined(separator: "\n").utf8)) as? [String: String])
        let requestID = try XCTUnwrap(json["id"])
        let root = AppPaths.supportURL.appendingPathComponent("Queue/inbox")
        let requestURL = root.appendingPathComponent(requestID + ".json")
        defer { try? FileManager.default.removeItem(at: requestURL) }
        let request = try JSONDecoder().decode(BuildRequest.self, from: Data(contentsOf: requestURL))
        XCTAssertEqual(request.projectId, project.id)
        XCTAssertEqual(request.installOnDevice, true)
        XCTAssertEqual(request.action, "enqueue")
    }

    func testDistributionHistoryRetainsAnEarlierRequestsDeliveryAfterReload() throws {
        let project = Project(name: "Fixture", path: "/tmp/Fixture.xcodeproj", isWorkspace: false)
        let plan = DistributionPlan(destinations: [.network, .local])
        let original = BuildRequest(projectPath: project.path, distribution: plan)
        let other = BuildRequest(projectId: UUID(), distribution: plan)
        let later = BuildRequest(projectId: project.id, distribution: plan)
        let legacy = BuildRequest(projectId: project.id)
        let retry = BuildRequest(action: "retry-delivery", projectId: project.id, targetId: original.id,
                                 distribution: DistributionPlan(destinations: [.network]))
        let local = DistributionReceipt(destination: .local, state: "succeeded", detail: "Local ZIP")
        let stalled = DistributionReceipt(destination: .network, state: "interrupted", detail: "Worker stopped")
        let recovered = DistributionReceipt(destination: .network, state: "succeeded", detail: "Verified existing copy", copiedPath: "/fixture/ZIP")
        var state = BuildQueueState(jobs: [
            QueuedBuild(request: original, project: project, state: "interrupted", delivery: [stalled, local]),
            QueuedBuild(request: other, state: "queued"),
            QueuedBuild(request: later, project: project, state: "succeeded"),
            QueuedBuild(request: legacy, project: project, state: "succeeded"),
            QueuedBuild(request: retry, project: project, state: "queued")
        ])
        let queued = state.delivery(for: state.jobs[0], destination: .network)
        XCTAssertEqual(queued.attempt.id, retry.id)
        XCTAssertNil(queued.receipt)
        state.jobs[4].state = "succeeded"
        state.jobs[4].delivery = [recovered]
        let restored = try JSONDecoder().decode(BuildQueueState.self, from: JSONEncoder().encode(state))
        let requests = restored.distributionRequests(for: project.id)
        XCTAssertEqual(requests.map(\.id), [later.id, original.id])
        let saved = try XCTUnwrap(requests.last)
        XCTAssertEqual(restored.delivery(for: saved, destination: .network).receipt, recovered)
        XCTAssertEqual(restored.delivery(for: saved, destination: .network).attempt.id, retry.id)
        XCTAssertEqual(restored.delivery(for: saved, destination: .local).receipt, local)
        XCTAssertEqual(restored.delivery(for: saved, destination: .local).attempt.id, original.id)
    }

    func testCopyRetryUsesPackagedArtifactAndPreventsRepeatingSuccessfulDestinations() async throws {
        let model = AppModel()
        let queue = model.buildQueue
        queue.start(poll: false)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalArtifact = root.appendingPathComponent("Fixture.zip")
        let bytes = Data("packaged bytes".utf8)
        try bytes.write(to: originalArtifact)
        let checksum = try await DistributionService.sha256(originalArtifact)
        let project = Project(name: "Fixture", path: "/tmp/Fixture.xcodeproj", isWorkspace: false)
        let realRunner = try XCTUnwrap(queue.run)
        queue.resolve = { _ in (project, AppSettings()) }
        queue.run = { _ in
            queue.recordPhases(build: "succeeded", package: "succeeded", artifactPath: originalArtifact.path)
            do { try queue.recordPackageChecksum(checksum) }
            catch { XCTFail("Could not save the fixture package checksum: \(error.localizedDescription)") }
            queue.recordDelivery(.init(destination: .local, state: "failed", detail: "Folder disappeared"))
            queue.recordDelivery(.init(destination: .iCloud, state: "succeeded", detail: "Copied"))
            queue.complete(state: "succeeded", artifactPath: originalArtifact.path)
        }
        let original = BuildRequest(projectId: project.id, distribution: .init(destinations: [.local, .iCloud], folders: [.local: root.path]))
        try queue.submit(original)
        queue.tick()
        let saved = try XCTUnwrap(queue.state.jobs.first { $0.id == original.id })
        XCTAssertEqual(saved.retryableDestinations, [.local])

        queue.run = realRunner
        let attempts = DistributionPlan(destinations: [.local], folders: [.local: root.path])
        let changed = BuildRequest(action: "retry-delivery", projectId: project.id, targetId: original.id, distribution: attempts)
        try Data("replaced bytes".utf8).write(to: originalArtifact, options: .atomic)
        try queue.submit(changed)
        queue.tick()
        for _ in 0..<50 where queue.state.jobs.last?.state == "running" {
            try await Task.sleep(for: .milliseconds(20))
        }
        let blocked = try XCTUnwrap(queue.state.jobs.first { $0.id == changed.id })
        XCTAssertEqual(blocked.packageSHA256, checksum)
        XCTAssertEqual(blocked.state, "failed")
        XCTAssertEqual(blocked.delivery?.first?.detail, "The copy does not match the original package checksum.")
        let rejectedFolder = root.appendingPathComponent(changed.id.uuidString)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: rejectedFolder.path), [])

        try bytes.write(to: originalArtifact, options: .atomic)
        // The earlier attempt completed the file copy but lost its receipt.
        let copied = rejectedFolder.appendingPathComponent("Fixture.zip")
        try bytes.write(to: copied)
        let retry = BuildRequest(action: "retry-delivery", projectId: project.id, targetId: original.id, distribution: attempts)
        try queue.submit(retry)
        queue.tick()
        for _ in 1...50 where queue.state.jobs.last?.state == "running" {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(try Data(contentsOf: copied), bytes)
        let recovered = try XCTUnwrap(queue.state.jobs.last)
        XCTAssertEqual(recovered.state, "succeeded")
        XCTAssertEqual(recovered.artifactPath, originalArtifact.path)
        XCTAssertEqual(recovered.delivery?.first?.copiedPath, copied.path)
        XCTAssertTrue(recovered.delivery?.first?.detail.hasPrefix("Verified existing copy at ") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(retry.id.uuidString).path))
        XCTAssertTrue(queue.state.jobs.first { $0.id == original.id }?.delivery?.contains {
            $0.destination == .iCloud && $0.state == "succeeded"
        } == true)
        let differentFolder = DistributionPlan(destinations: [.local], folders: [.local: root.appendingPathComponent("Other").path])
        XCTAssertTrue(queue.state.copyRecoveryRequests(for: recovered, destination: .local, using: differentFolder).isEmpty)
        XCTAssertEqual(model.engine.status, .idle)

        var duplicate = retry
        duplicate.id = UUID()
        try queue.submit(duplicate)
        queue.tick()
        XCTAssertEqual(queue.state.jobs.last?.state, "rejected")
    }

    func testGitHubRetryRejectsChangedReleaseSettingsAndPackageBytes() async throws {
        let model = AppModel()
        let queue = model.buildQueue
        queue.start(poll: false)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let artifact = root.appendingPathComponent("Fixture.zip")
        try Data("original package".utf8).write(to: artifact)
        let digest = try await DistributionService.sha256(artifact)
        let project = Project(name: "Fixture", path: "/tmp/Fixture.xcodeproj", isWorkspace: false)
        let realRunner = try XCTUnwrap(queue.run)
        queue.resolve = { _ in (project, AppSettings()) }
        queue.run = { _ in
            queue.recordPhases(build: "succeeded", package: "succeeded", artifactPath: artifact.path)
            do { try queue.recordReleaseCheckpoint(sha256: digest, remoteID: 24) }
            catch { XCTFail(error.localizedDescription) }
            queue.recordDelivery(.init(destination: .github, state: "failed", detail: "Publication was interrupted"))
            queue.complete(state: "succeeded", artifactPath: artifact.path)
        }
        let plan = DistributionPlan(destinations: [.github], repository: "fixture/project",
                                    releaseTag: "test/1", expectedRevision: String(repeating: "a", count: 40))
        let original = BuildRequest(projectId: project.id, distribution: plan)
        try queue.submit(original)
        queue.tick()
        XCTAssertEqual(queue.state.jobs.last?.retryableDestinations, [.github])
        queue.run = realRunner

        var changedPlan = plan
        changedPlan.releaseTag = "other"
        let wrong = BuildRequest(action: "retry-delivery", projectId: project.id,
                                 targetId: original.id, distribution: changedPlan)
        try queue.submit(wrong)
        queue.tick()
        XCTAssertEqual(queue.state.jobs.last?.state, "rejected")

        try Data("replacement package".utf8).write(to: artifact)
        let retry = BuildRequest(action: "retry-delivery", projectId: project.id,
                                 targetId: original.id, distribution: plan)
        try queue.submit(retry)
        queue.tick()
        for _ in 1...50 where queue.state.jobs.last?.state == "running" {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let result = try XCTUnwrap(queue.state.jobs.last)
        XCTAssertEqual(result.remoteReleaseID, 24)
        XCTAssertEqual(result.releaseArtifactSHA256, digest)
        XCTAssertEqual(result.state, "failed")
        XCTAssertEqual(result.delivery?.first?.detail, "The package no longer matches the original release artifact.")
    }

    /// Real local chain: bundled Python CLI -> durable inbox -> AppModel ->
    /// xcodebuild -> BuildEngine -> IPAPackager -> JSON receipt. No signing,
    /// network dependencies, iCloud output, device install or UI automation.
    func testCLIThroughRealBuildEngineProducesIsolatedIPAsAfterFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("queue-e2e-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let projectURL = root.appendingPathComponent("Fixture.xcodeproj")
        try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
        try "int main(void) { return 0; }".write(to: root.appendingPathComponent("main.c"), atomically: true, encoding: .utf8)
        try "DEVELOPMENT_TEAM[sdk=iphoneos*] = OLDTEAMAAA\n".write(
            to: root.appendingPathComponent("FixtureSigning.xcconfig"), atomically: true, encoding: .utf8)
        let pbx = """
        { archiveVersion = 1; objectVersion = 56; objects = {
          A00000000000000000000001 = { isa = PBXProject; mainGroup = A00000000000000000000002;
            buildConfigurationList = A00000000000000000000008; compatibilityVersion = "Xcode 14.0";
            targets = (A00000000000000000000003); };
          A00000000000000000000002 = { isa = PBXGroup; sourceTree = "<group>";
            children = (A00000000000000000000004, A00000000000000000000005); };
          A00000000000000000000003 = { isa = PBXNativeTarget; name = Fixture;
            buildConfigurationList = A00000000000000000000009;
            buildPhases = (A00000000000000000000006); productReference = A00000000000000000000005;
            productType = "com.apple.product-type.application"; };
          A00000000000000000000004 = { isa = PBXFileReference; path = main.c; sourceTree = "<group>"; lastKnownFileType = sourcecode.c.c; };
          A00000000000000000000005 = { isa = PBXFileReference; path = Fixture.app; sourceTree = BUILT_PRODUCTS_DIR; explicitFileType = wrapper.application; };
          A00000000000000000000006 = { isa = PBXSourcesBuildPhase; files = (A00000000000000000000007); };
          A00000000000000000000007 = { isa = PBXBuildFile; fileRef = A00000000000000000000004; };
          A00000000000000000000008 = { isa = XCConfigurationList; buildConfigurations = (A0000000000000000000000A); defaultConfigurationName = Release; };
          A00000000000000000000009 = { isa = XCConfigurationList; buildConfigurations = (A0000000000000000000000B); defaultConfigurationName = Release; };
          A0000000000000000000000A = { isa = XCBuildConfiguration; name = Release; buildSettings = { SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 15.0; }; };
          A0000000000000000000000F = { isa = PBXFileReference; path = FixtureSigning.xcconfig; sourceTree = SOURCE_ROOT; lastKnownFileType = text.xcconfig; };
          A0000000000000000000000B = {
            isa = XCBuildConfiguration;
            baseConfigurationReference = A0000000000000000000000F;
            name = Release;
            buildSettings = {
              PRODUCT_NAME = Fixture; PRODUCT_BUNDLE_IDENTIFIER = "local.queue.fixture";
              "PRODUCT_BUNDLE_IDENTIFIER[sdk=iphonesimulator*]" = "local.queue.fixture.simulator";
              INFOPLIST_KEY_CFBundleDisplayName = "Device Fixture";
              "INFOPLIST_KEY_CFBundleDisplayName[sdk=iphonesimulator*]" = "Simulator Fixture";
              CODE_SIGNING_ALLOWED = NO; CODE_SIGN_STYLE = Automatic; GENERATE_INFOPLIST_FILE = YES;
              "DEVELOPMENT_TEAM[sdk=iphonesimulator*]" = SIMTEAMAAA;
              MARKETING_VERSION = 1.0; CURRENT_PROJECT_VERSION = 1; TARGETED_DEVICE_FAMILY = "1,2";
            };
          };
        }; rootObject = A00000000000000000000001; }
        """
        try pbx.write(to: projectURL.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)
        let secondProjectURL = root.appendingPathComponent("Second.xcodeproj")
        try FileManager.default.copyItem(at: projectURL, to: secondProjectURL)
        let secondPBX = pbx
            .replacingOccurrences(of: "children = (A00000000000000000000004, A00000000000000000000005);",
                                  with: "children = (A00000000000000000000004, A00000000000000000000005, A000000000000000000000B0);")
            .replacingOccurrences(of: "buildPhases = (A00000000000000000000006);",
                                  with: "buildPhases = (A00000000000000000000006, A000000000000000000000B1);")
            .replacingOccurrences(of: "buildConfigurations = (A0000000000000000000000A);",
                                  with: "buildConfigurations = (A0000000000000000000000A, A000000000000000000000AA);")
            .replacingOccurrences(of: "buildConfigurations = (A0000000000000000000000B);",
                                  with: "buildConfigurations = (A0000000000000000000000B, A000000000000000000000AB);")
            .replacingOccurrences(of: "}; rootObject =", with: """
              A000000000000000000000B0 = { isa = PBXFileReference; path = InfoPlist.xcstrings; sourceTree = "<group>"; lastKnownFileType = text.json.xcstrings; };
              A000000000000000000000B1 = { isa = PBXResourcesBuildPhase; files = (A000000000000000000000B2); };
              A000000000000000000000B2 = { isa = PBXBuildFile; fileRef = A000000000000000000000B0; };
              A000000000000000000000AA = { isa = XCBuildConfiguration; name = Staging; buildSettings = { SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 15.0; }; };
              A000000000000000000000AB = { isa = XCBuildConfiguration; name = Staging; buildSettings = {
                PRODUCT_NAME = Fixture; PRODUCT_BUNDLE_IDENTIFIER = "local.queue.staging";
                CODE_SIGNING_ALLOWED = NO; CODE_SIGN_STYLE = Automatic; GENERATE_INFOPLIST_FILE = YES;
                INFOPLIST_FILE = StagingInfo.plist; INFOPLIST_KEY_CFBundleDisplayName = "Generated Staging";
                DEVELOPMENT_TEAM = STAGETEAM1; MARKETING_VERSION = 5.2; CURRENT_PROJECT_VERSION = 23;
                TARGETED_DEVICE_FAMILY = "1,2";
              }; };
            }; rootObject =
            """)
        try secondPBX.write(to: secondProjectURL.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)
        XCTAssertTrue(BuildBrandingService.writePlist([
            "CFBundleDisplayName": "Source Staging", "CFBundleIdentifier": "local.queue.source",
            "CFBundleShortVersionString": "8.8", "CFBundleVersion": "99"
        ], to: root.appendingPathComponent("StagingInfo.plist")))
        try """
        {
          "sourceLanguage": "en",
          "strings": {
            "CFBundleDisplayName": {
              "localizations": {
                "en": { "stringUnit": { "state": "translated", "value": "English Staging" } },
                "fr": { "stringUnit": { "state": "translated", "value": "Notes de test" } }
              }
            }
          },
          "version": "1.0"
        }
        """.write(to: root.appendingPathComponent("InfoPlist.xcstrings"), atomically: true, encoding: .utf8)
        let workspaceURL = root.appendingPathComponent("Fixture.xcworkspace")
        let schemes = workspaceURL.appendingPathComponent("xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: schemes, withIntermediateDirectories: true)
        try #"<Workspace version="1.0"><FileRef location="group:Second.xcodeproj"/></Workspace>"#
            .write(to: workspaceURL.appendingPathComponent("contents.xcworkspacedata"), atomically: true, encoding: .utf8)
        try """
        <Scheme version="1.7"><BuildAction><BuildActionEntries>
          <BuildActionEntry buildForRunning="YES" buildForArchiving="YES">
            <BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="A00000000000000000000003"
              BuildableName="Fixture.app" BlueprintName="Fixture" ReferencedContainer="container:Second.xcodeproj"/>
          </BuildActionEntry>
        </BuildActionEntries></BuildAction><LaunchAction buildConfiguration="Release"/></Scheme>
        """.write(to: schemes.appendingPathComponent("WorkspaceFixture.xcscheme"), atomically: true, encoding: .utf8)
        var workspace = Project(name: "Fixture", path: workspaceURL.path, isWorkspace: true)
        workspace.selectedScheme = "WorkspaceFixture"
        workspace.destination = .genericIOSSimulator
        let workspaceRelease = try await XcodeBuildService.resolvedTargets(for: workspace)
        let workspaceConfigurations = await XcodeBuildService.memberConfigurations(for: workspaceRelease)
        XCTAssertEqual(workspaceConfigurations, ["Release", "Staging"])
        workspace.selectedConfiguration = "Staging"
        let workspaceStaging = try await XcodeBuildService.resolvedTargets(for: workspace)
        let stagingTarget = try XCTUnwrap(workspaceStaging.first(where: \.isApplication))
        XCTAssertEqual(stagingTarget.configuration, "Staging")
        XCTAssertEqual(stagingTarget.team, "STAGETEAM1")
        XCTAssertEqual(stagingTarget.bundleIdentifier, "local.queue.staging")
        XCTAssertEqual(stagingTarget.displayName, "Generated Staging")
        XCTAssertEqual(stagingTarget.localizedDisplayName(preferences: ["fr-CA"]), .init(value: "Notes de test", language: "fr"))
        XCTAssertEqual(stagingTarget.localizedDisplayName(preferences: ["de"]), .init(value: "English Staging", language: "en"))
        XCTAssertEqual(stagingTarget.marketingVersion, "5.2")
        XCTAssertEqual(stagingTarget.buildNumber, "23")

        var signingProject = Project(name: "Fixture", path: projectURL.path, isWorkspace: false)
        signingProject.selectedScheme = "Fixture"
        let baselineTargets = try await XcodeBuildService.resolvedTargets(for: signingProject)
        let signingTarget = try XCTUnwrap(baselineTargets.first { $0.target == "Fixture" })
        XCTAssertEqual(signingTarget.team, "OLDTEAMAAA")
        XCTAssertEqual(signingTarget.settings["PLATFORM_NAME"], "iphoneos")
        XCTAssertEqual(signingTarget.bundleIdentifier, "local.queue.fixture")
        XCTAssertEqual(signingTarget.displayName, "Device Fixture")
        var simulatorProject = signingProject
        simulatorProject.destination = .genericIOSSimulator
        let simulatorTargets = try await XcodeBuildService.resolvedTargets(for: simulatorProject)
        let simulator = try XCTUnwrap(simulatorTargets.first { $0.id == signingTarget.id })
        XCTAssertEqual(simulator.settings["PLATFORM_NAME"], "iphonesimulator")
        XCTAssertEqual(simulator.bundleIdentifier, "local.queue.fixture.simulator")
        XCTAssertEqual(simulator.displayName, "Simulator Fixture")
        XCTAssertEqual(simulator.team, "SIMTEAMAAA")
        let edited = try SigningProjectEditor.preview(signingTarget, team: "NEWTEAMAAA")
        XCTAssertTrue(edited.matches(signingTarget))
        XCTAssertFalse(edited.matches(simulator))
        XCTAssertEqual(edited.settingKey, "DEVELOPMENT_TEAM[sdk=iphoneos*]")
        try await SigningProjectEditor.apply(edited) {
            try await XcodeBuildService.resolvedTargets(for: signingProject)
                .contains { $0.target == "Fixture" && $0.team == "NEWTEAMAAA" }
        }
        let unaffectedSimulator = try await XcodeBuildService.resolvedTargets(for: simulatorProject)
        XCTAssertEqual(unaffectedSimulator.first { $0.id == simulator.id }?.team, "SIMTEAMAAA")
        let inherited = try String(contentsOf: root.appendingPathComponent("FixtureSigning.xcconfig"), encoding: .utf8)
        XCTAssertEqual(inherited, "DEVELOPMENT_TEAM[sdk=iphoneos*] = OLDTEAMAAA\n")
        try SigningProjectEditor.rollback(edited)
        let restoredTargets = try await XcodeBuildService.resolvedTargets(for: signingProject)
        XCTAssertEqual(restoredTargets.first { $0.target == "Fixture" }?.team, "OLDTEAMAAA")
        XCTAssertEqual(try Data(contentsOf: edited.file), edited.before)

        let model = AppModel()
        model.settings.settings.notifyOnBuildComplete = false
        let cli = try XCTUnwrap(Bundle.main.url(forResource: "iosbuild", withExtension: "py"))
        var ids: [UUID] = []
        for (index, scheme) in ["MissingScheme", "Fixture", "Fixture"].enumerated() {
            let lines = try await ShellRunner.collect(command: "/usr/bin/python3", arguments: [
                cli.path, "--support-dir", AppPaths.supportURL.path, "--no-launch", "enqueue",
                "--project", (index == 2 ? secondProjectURL : projectURL).path, "--scheme", scheme, "--output", root.appendingPathComponent("output").path
            ])
            let data = Data(lines.joined(separator: "\n").utf8)
            let response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
            ids.append(try XCTUnwrap(UUID(uuidString: try XCTUnwrap(response["id"]))))
        }
        let workflowOutput = root.appendingPathComponent("workflow-output")
        try FileManager.default.createDirectory(at: workflowOutput, withIntermediateDirectories: true)
        let environment = ProcessInfo.processInfo.environment
        let networkFixture = environment["BUILDLUME_QA_NETWORK_FOLDER"]
        let externalFixture = environment["BUILDLUME_QA_EXTERNAL_FOLDER"]
        let cancelDuringDelivery = networkFixture != nil && environment["BUILDLUME_QA_CANCEL_NETWORK_AFTER_LOCAL"] == "1"
        let disconnected = root.appendingPathComponent("Disconnected Share", isDirectory: true)
        let destinations: [DistributionDestination] = cancelDuringDelivery ? [.local, .network, .github, .device] : [.network, .github, .device, .local]
        var plan = DistributionPlan(destinations: destinations,
            folders: [.local: workflowOutput.path, .network: networkFixture ?? disconnected.path],
            repository: "fixture/unreachable", releaseTag: "test", deviceID: "fixture-phone",
            expectedRevision: String(repeating: "f", count: 40))
        if let externalFixture {
            plan.destinations.append(.external)
            plan.folders[.external] = externalFixture
        }
        let projectAlias = root.appendingPathComponent("Workflow Alias.xcodeproj")
        try FileManager.default.createSymbolicLink(at: projectAlias, withDestinationURL: projectURL)
        let workflow = BuildRequest(projectPath: projectAlias.path, scheme: "Fixture", distribution: plan)
        // Non-Git fixture forces the preflight to fail without any external request.
        model.buildQueue.start(poll: false)
        try model.buildQueue.submit(workflow)
        ids.append(workflow.id)
        var sawCLIProgress = false
        var sawWaitingBadge = false
        var cancelledActiveDelivery = false
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            model.buildQueue.tick()
            sawCLIProgress = sawCLIProgress || model.buildPercent != nil
            sawWaitingBadge = sawWaitingBadge || model.buildQueue.pendingCount > 0
            let jobs = model.buildQueue.state.jobs.filter { ids.contains($0.id) }
            if cancelDuringDelivery, !cancelledActiveDelivery,
               let active = jobs.first(where: { $0.id == workflow.id }),
               active.delivery?.contains(where: { $0.destination == .network && $0.state == "running" }) == true {
                try model.cancelBuildRequest(workflow.id)
                cancelledActiveDelivery = true
            }
            if jobs.count == ids.count && jobs.allSatisfy({ ["failed", "succeeded", "rejected", "cancelled"].contains($0.state) }) { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let jobs = ids.compactMap { id in model.buildQueue.state.jobs.first { $0.id == id } }
        XCTAssertEqual(jobs.map(\.state), ["failed", "succeeded", "succeeded", cancelDuringDelivery ? "cancelled" : "succeeded"], model.engine.lastError ?? "")
        let persistedFailure = try XCTUnwrap(BuildHistoryStore().builds.first { $0.requestID == ids[0] })
        XCTAssertEqual(persistedFailure.status, .failed)
        let failureLog = try XCTUnwrap(persistedFailure.log)
        XCTAssertTrue(failureLog.contains("MissingScheme"))
        XCTAssertTrue(failureLog.contains("does not contain a scheme named"))
        XCTAssertTrue(failureLog.contains("exited with code"))
        XCTAssertTrue(sawCLIProgress, "CLI builds must feed the same menu-bar progress as manual builds")
        XCTAssertTrue(sawWaitingBadge, "Pending CLI jobs must feed the menu-bar waiting count")
        let paths = jobs.compactMap(\.artifactPath)
        XCTAssertEqual(Set(paths).count, 3)
        let finished = try XCTUnwrap(jobs.last)
        let workflowProject = try XCTUnwrap(finished.project)
        XCTAssertEqual(finished.id, workflow.id)
        XCTAssertNil(workflow.projectId)
        let registeredByCLI = try XCTUnwrap(jobs.first?.project)
        XCTAssertEqual(workflowProject.id, registeredByCLI.id)
        XCTAssertEqual(workflowProject.path, registeredByCLI.path)
        XCTAssertTrue(model.canOpenDistributionRequest(workflow.id))
        model.openDistributionRequest(workflow.id)
        XCTAssertEqual(model.selection, .distribution)
        XCTAssertEqual(model.selectedProjectId, workflowProject.id)
        XCTAssertEqual(model.selectedDistributionRequest(for: workflowProject.id), workflow.id)
        XCTAssertTrue(model.buildQueue.state.distributionRequests(for: workflowProject.id).contains { $0.id == workflow.id })
        let delivery = try XCTUnwrap(finished.delivery)
        XCTAssertEqual(delivery.first { $0.destination == .github }?.state, cancelDuringDelivery ? "cancelled" : "failed")
        XCTAssertEqual(delivery.first { $0.destination == .device }?.state, cancelDuringDelivery ? "cancelled" : "failed")
        if !cancelDuringDelivery {
            XCTAssertEqual(delivery.first { $0.destination == .device }?.detail, "Device installation needs an Apple signing identity.")
        }
        XCTAssertEqual(delivery.first { $0.destination == .local }?.state, "succeeded")
        if externalFixture != nil, !cancelDuringDelivery {
            let external = try XCTUnwrap(delivery.first { $0.destination == .external })
            XCTAssertEqual(external.state, "succeeded", external.detail)
            let copied = URL(fileURLWithPath: try XCTUnwrap(external.copiedPath))
            let packaged = URL(fileURLWithPath: try XCTUnwrap(finished.artifactPath))
            XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: packaged))
        }
        let networkResult = try XCTUnwrap(delivery.first { $0.destination == .network })
        if cancelDuringDelivery {
            XCTAssertTrue(cancelledActiveDelivery)
            XCTAssertEqual(finished.packagePhase, "succeeded")
            XCTAssertEqual(finished.buildPhase, "succeeded")
            XCTAssertEqual(networkResult.state, "cancelled")
            XCTAssertTrue(finished.retryableDestinations.contains(.network))
            XCTAssertFalse(finished.retryableDestinations.contains(.local))
        } else if networkFixture == nil {
            XCTAssertEqual(networkResult.state, "failed", networkResult.detail)
            XCTAssertNil(networkResult.copiedPath)
            XCTAssertFalse(FileManager.default.fileExists(atPath: disconnected.path))
        } else {
            if ProcessInfo.processInfo.environment["BUILDLUME_QA_EXPECT_NETWORK_TIMEOUT"] == "1" {
                XCTAssertEqual(networkResult.state, "failed", networkResult.detail)
                XCTAssertTrue(networkResult.detail.contains("did not respond"))
                XCTAssertNil(networkResult.copiedPath)
            } else {
                XCTAssertEqual(networkResult.state, "succeeded", networkResult.detail)
                let copied = URL(fileURLWithPath: try XCTUnwrap(networkResult.copiedPath))
                let packaged = URL(fileURLWithPath: try XCTUnwrap(jobs.last?.artifactPath))
                XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: packaged))
            }
        }
        for path in paths {
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
            let contents = try await ShellRunner.collect(command: "/usr/bin/unzip", arguments: ["-Z1", path])
            XCTAssertTrue(contents.contains("Payload/Fixture.app/Fixture"))
        }

        let workspaceRegistration = try XCTUnwrap(model.addProject(from: workspaceURL))
        model.projects.update(workspaceRegistration.id) { $0.setAppDisplayNameOverride("Staging Notes", for: stagingTarget) }
        let stagingBuild = BuildRequest(projectId: workspaceRegistration.id, scheme: workspace.selectedScheme,
                                        targetSelection: stagingTarget.id, configurationName: "Staging",
                                        destination: .genericIOSSimulator,
                                        distribution: DistributionPlan(destinations: [.local], folders: [.local: workflowOutput.path]))
        var phaseTransitions: [String] = []
        var sawCopyStarted = false
        let phaseListener = model.buildQueue.$state.sink { state in
            guard let job = state.jobs.first(where: { $0.id == stagingBuild.id }),
                  let build = job.buildPhase, let package = job.packagePhase else { return }
            let phases = build + "/" + package
            if phaseTransitions.last != phases { phaseTransitions.append(phases) }
            if job.delivery?.first?.state == "running" { sawCopyStarted = true }
        }
        defer { phaseListener.cancel() }
        try model.submitWorkflow(stagingBuild)
        let stagingDeadline = Date().addingTimeInterval(30)
        while Date() < stagingDeadline,
              model.buildQueue.state.jobs.contains(where: { $0.id == stagingBuild.id && ["queued", "running"].contains($0.state) }) {
            model.buildQueue.tick()
            try await Task.sleep(for: .milliseconds(100))
        }
        let stagingJob = try XCTUnwrap(model.buildQueue.state.jobs.first { $0.id == stagingBuild.id })
        XCTAssertEqual(stagingJob.state, "succeeded", stagingJob.error ?? "")
        XCTAssertEqual(stagingJob.delivery?.first?.state, "succeeded")
        XCTAssertEqual(phaseTransitions, ["preparing/pending", "running/pending", "succeeded/running", "succeeded/succeeded"])
        XCTAssertTrue(sawCopyStarted)
        let stagingRecord = try XCTUnwrap(model.history.builds.first { $0.requestID == stagingBuild.id })
        XCTAssertEqual(stagingRecord.configuration, "Staging")
        XCTAssertEqual(stagingRecord.version, "5.2")
        XCTAssertEqual(stagingRecord.buildNumber, "23")
        let stagedPath = try XCTUnwrap(stagingJob.delivery?.first?.copiedPath)
        let stagedChecksum = try await DistributionService.sha256(URL(fileURLWithPath: stagedPath))
        XCTAssertEqual(stagingJob.packageSHA256, stagedChecksum)
        let unchanged = try XcodeBuildService.locateApp(for: XCTUnwrap(stagingJob.project))
        // The linker signs the executable before there is a full bundle resource seal.
        let simulatorSignature = try XcodeBuildService.signingInformation(at: unchanged)
        try await IPAPackager.withDeviceApp(in: URL(fileURLWithPath: stagedPath), expectedSHA256: nil) { app, _ in
            XCTAssertEqual(try XcodeBuildService.signingInformation(at: app, strict: true), simulatorSignature)
            let info = try XCTUnwrap(BuildBrandingService.readPlist(at: app.appendingPathComponent("Info.plist")))
            XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Staging Notes")
            let table = BuildBrandingService.readPlist(at: app.appendingPathComponent("fr.lproj/InfoPlist.strings"))
            XCTAssertEqual(table?["CFBundleDisplayName"] as? String, "Staging Notes")
        }
        let sourceInfo = try XCTUnwrap(BuildBrandingService.readPlist(at: unchanged.appendingPathComponent("Info.plist")))
        XCTAssertEqual(sourceInfo["CFBundleDisplayName"] as? String, "Generated Staging")
        XCTAssertEqual(sourceInfo["CFBundleIdentifier"] as? String, "local.queue.staging")
        let french = BuildBrandingService.readPlist(at: unchanged.appendingPathComponent("fr.lproj/InfoPlist.strings"))
        XCTAssertEqual(french?["CFBundleDisplayName"] as? String, "Notes de test")

        let macURL = root.appendingPathComponent("MacFixture.xcodeproj", isDirectory: true)
        try FileManager.default.createDirectory(at: macURL, withIntermediateDirectories: true)
        let usesBuildableFolder = try await AppIconCatalog.activeToolchain().majorVersion >= 16
        let macBase = pbx.replacingOccurrences(of: "SDKROOT = iphoneos; IPHONEOS_DEPLOYMENT_TARGET = 15.0;",
                                              with: "SDKROOT = macosx; MACOSX_DEPLOYMENT_TARGET = 13.0;")
            .replacingOccurrences(of: "children = (A00000000000000000000004, A00000000000000000000005);",
                                  with: "children = (A00000000000000000000004, A00000000000000000000005, A0000000000000000000000C);")
            .replacingOccurrences(of: "buildPhases = (A00000000000000000000006);",
                                  with: "buildPhases = (A00000000000000000000006, A0000000000000000000000D);")
        let macPBX: String
        let assetRoot: URL
        if usesBuildableFolder {
            macPBX = macBase
                .replacingOccurrences(of: "objectVersion = 56;", with: "objectVersion = 77;")
                .replacingOccurrences(of: "productReference = A00000000000000000000005;",
                    with: "productReference = A00000000000000000000005; fileSystemSynchronizedGroups = (A0000000000000000000000C);")
                .replacingOccurrences(of: "}; rootObject =", with: """
                  A0000000000000000000000C = { isa = PBXFileSystemSynchronizedRootGroup; path = MacResources; sourceTree = "<group>";
                    exceptions = (A0000000000000000000000E); explicitFileTypes = {}; explicitFolders = (); };
                  A0000000000000000000000D = { isa = PBXResourcesBuildPhase; files = (); };
                  A0000000000000000000000E = { isa = PBXFileSystemSynchronizedBuildFileExceptionSet;
                    target = A00000000000000000000003;
                    membershipExceptions = ("Excluded.xcassets", "Unused/InfoPlist.xcstrings"); };
                }; rootObject =
                """)
            assetRoot = root.appendingPathComponent("MacResources", isDirectory: true)
            let unused = assetRoot.appendingPathComponent("Unused", isDirectory: true)
            try FileManager.default.createDirectory(at: unused, withIntermediateDirectories: true)
            try "This catalog must be excluded.".write(to: unused.appendingPathComponent("InfoPlist.xcstrings"),
                                                        atomically: true, encoding: .utf8)
            let locale = assetRoot.appendingPathComponent("fr.lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: locale, withIntermediateDirectories: true)
            try #""CFBundleDisplayName" = "Carnet Mac";"#.write(to: locale.appendingPathComponent("InfoPlist.strings"),
                                                                 atomically: true, encoding: .utf8)
            try FileManager.default.createDirectory(at: assetRoot.appendingPathComponent("Excluded.xcassets/Excluded.appiconset"),
                                                    withIntermediateDirectories: true)
        } else {
            macPBX = macBase.replacingOccurrences(of: "}; rootObject =", with: """
              A0000000000000000000000C = { isa = PBXFileReference; path = Assets.xcassets; sourceTree = "<group>"; lastKnownFileType = folder.assetcatalog; };
              A0000000000000000000000D = { isa = PBXResourcesBuildPhase; files = (A0000000000000000000000E); };
              A0000000000000000000000E = { isa = PBXBuildFile; fileRef = A0000000000000000000000C; };
            }; rootObject =
            """)
            assetRoot = root
        }
        try macPBX.write(to: macURL.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)
        let assets = assetRoot.appendingPathComponent("Assets.xcassets")
        let icon = assets.appendingPathComponent("DistributionIcon.appiconset")
        try FileManager.default.createDirectory(at: icon, withIntermediateDirectories: true)
        try #"{"info":{"author":"xcode","version":1}}"#.write(
            to: assets.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
        let manifest = icon.appendingPathComponent("Contents.json")
        let originalManifest = Data("""
        {"images":[{"idiom":"mac","size":"16x16","scale":"1x"},
                   {"idiom":"mac","size":"16x16","scale":"2x"},
                   {"filename":"Icon.png","idiom":"mac","size":"512x512","scale":"2x"}],
         "info":{"author":"xcode","version":1}}
        """.utf8)
        try originalManifest.write(to: manifest)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.bitmapData?.initialize(repeating: 80, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        let originalIcon = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try originalIcon.write(to: icon.appendingPathComponent("Icon.png"))
        bitmap.bitmapData?.initialize(repeating: 160, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        let replacementIcon = root.appendingPathComponent("Replacement.png")
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: replacementIcon)
        let backup = root.appendingPathComponent("MacIconBackup.json")
        try AppIconCatalog.edit(.standard, in: .init(url: icon), image: replacementIcon, backup: backup, platform: .macOS)
        let generated = try XCTUnwrap(AppIconCatalog.loadBackup(backup)).generatedImages
        let dimensions = try generated.map { file in
            try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file.url))).pixelsWide
        }
        XCTAssertEqual(dimensions, [16, 32, 1024])
        let mac = try XCTUnwrap(model.addProject(from: macURL))
        var macSelection = mac
        macSelection.selectedScheme = "Fixture"
        macSelection.destination = .macOS
        let macTargets = try await XcodeBuildService.resolvedTargets(for: macSelection, includeLocalizedNames: true)
        let macTarget = try XCTUnwrap(macTargets.first(where: \.isApplication))
        if usesBuildableFolder {
            XCTAssertEqual(macTarget.localizedDisplayName(preferences: ["fr-CA"]), .init(value: "Carnet Mac", language: "fr"))
        }
        let unrelatedIcon = root.appendingPathComponent("Other/Assets.xcassets/DistributionIcon.appiconset")
        try FileManager.default.createDirectory(at: unrelatedIcon, withIntermediateDirectories: true)
        let scopedIcons = await AppIconCatalog.resources(for: macTarget)
        XCTAssertTrue(scopedIcons.verifiedMembership)
        XCTAssertEqual(scopedIcons.resources.map { $0.url.resolvingSymlinksInPath().path }, [icon.resolvingSymlinksInPath().path])
        var unresolvedMembership = macTarget
        unresolvedMembership.settings["PROJECT_FILE_PATH"] = nil
        let folderIcons = await AppIconCatalog.resources(for: unresolvedMembership)
        XCTAssertFalse(folderIcons.verifiedMembership)
        XCTAssertEqual(folderIcons.resources.filter { $0.name == "DistributionIcon" }.count, 2)
        model.projects.update(mac.id) {
            $0.displayNameOverride = "Custom Notes"
            $0.setAppIconSource("DistributionIcon", for: macTarget)
        }
        let macRequest = BuildRequest(projectId: mac.id, scheme: "Fixture", targetSelection: macTarget.id,
                                      destination: .macOS, exportFormat: .appZip,
                                      distribution: DistributionPlan(destinations: [.local], folders: [.local: workflowOutput.path]))
        try model.buildQueue.submit(macRequest)
        let macDeadline = Date().addingTimeInterval(30)
        while Date() < macDeadline {
            model.buildQueue.tick()
            if let latest = model.buildQueue.state.jobs.last, latest.id == macRequest.id,
               !["queued", "running"].contains(latest.state) { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let macJob = try XCTUnwrap(model.buildQueue.state.jobs.first { $0.id == macRequest.id })
        XCTAssertEqual(macJob.state, "succeeded", macJob.error ?? "")
        let macArchive = try XCTUnwrap(macJob.artifactPath)
        let macContents = try await ShellRunner.collect(command: "/usr/bin/unzip", arguments: ["-Z1", macArchive])
        XCTAssertTrue(macContents.contains("Custom Notes.app/Contents/MacOS/Fixture"))
        XCTAssertTrue(macContents.contains("Custom Notes.app/Contents/Resources/DistributionIcon.icns"))
        if usesBuildableFolder {
            let tablePath = "Custom Notes.app/Contents/Resources/fr.lproj/InfoPlist.strings"
            XCTAssertTrue(macContents.contains(tablePath))
            let originalApp = try XcodeBuildService.locateApp(for: XCTUnwrap(macJob.project))
            let originalTable = BuildBrandingService.readPlist(at: originalApp.appendingPathComponent("Contents/Resources/fr.lproj/InfoPlist.strings"))
            XCTAssertEqual(originalTable?["CFBundleDisplayName"] as? String, "Carnet Mac")
        }
        let macReceipt = try XCTUnwrap(macJob.delivery?.first)
        XCTAssertEqual(macReceipt.state, "succeeded", macReceipt.detail)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(macReceipt.copiedPath)))
        model.projects.update(mac.id) { $0.exportFormat = .appZip }
        let wrongFormat = BuildRequest(projectId: mac.id, scheme: "Fixture", targetSelection: macTarget.id,
                                       destination: .macOS, exportFormat: .ipa, distribution: macRequest.distribution)
        XCTAssertThrowsError(try model.submitWorkflow(wrongFormat))
        let rejection = try XCTUnwrap(model.buildQueue.state.jobs.first { $0.id == wrongFormat.id })
        XCTAssertEqual(rejection.state, "rejected")
        XCTAssertNil(rejection.artifactPath)

        XCTAssertTrue(model.branding.importIcon(from: replacementIcon, projectId: mac.id, appearanceKey: macTarget.appearanceKey))
        model.projects.update(mac.id) {
            $0.setAppIconSource(nil, for: macTarget)
            $0.setBundleIcon(true, for: macTarget)
        }
        let platformDefault = BuildRequest(projectId: mac.id, scheme: "Fixture", targetSelection: macTarget.id,
                                           destination: .macOS, distribution: macRequest.distribution)
        try model.submitWorkflow(platformDefault)
        let defaultDeadline = Date().addingTimeInterval(30)
        while Date() < defaultDeadline,
              model.buildQueue.state.jobs.contains(where: { $0.id == platformDefault.id && ["queued", "running"].contains($0.state) }) {
            model.buildQueue.tick()
            try await Task.sleep(for: .milliseconds(100))
        }
        let defaultJob = try XCTUnwrap(model.buildQueue.state.jobs.first { $0.id == platformDefault.id })
        XCTAssertEqual(defaultJob.state, "succeeded", defaultJob.error ?? "")
        let defaultArchive = URL(fileURLWithPath: try XCTUnwrap(defaultJob.artifactPath))
        XCTAssertEqual(defaultArchive.pathExtension, "dmg")
        let defaultCopy = try XCTUnwrap(defaultJob.delivery?.first)
        XCTAssertEqual(defaultCopy.state, "succeeded", defaultCopy.detail)
        let copiedImage = URL(fileURLWithPath: try XCTUnwrap(defaultCopy.copiedPath))
        XCTAssertEqual(try Data(contentsOf: copiedImage), try Data(contentsOf: defaultArchive))
        _ = try await ShellRunner.collect(command: "/usr/bin/hdiutil", arguments: ["verify", copiedImage.path])
        XCTAssertEqual(model.projects.project(with: mac.id)?.exportFormat, .appZip)
        let brandedRecord = try XCTUnwrap(model.history.builds.first { $0.requestID == platformDefault.id })
        XCTAssertEqual(brandedRecord.appearanceKey, macTarget.appearanceKey)
        let brandedApp = URL(fileURLWithPath: try XCTUnwrap(brandedRecord.appPath))
        let brandedInfo = try XCTUnwrap(BuildBrandingService.readPlist(at: brandedApp.appendingPathComponent("Contents/Info.plist")))
        XCTAssertEqual(brandedInfo["CFBundleIconFile"] as? String, "AppIcon")
        XCTAssertTrue(FileManager.default.fileExists(atPath: brandedApp.appendingPathComponent("Contents/Resources/AppIcon.icns").path))
        let unmodifiedApp = try XcodeBuildService.locateApp(for: XCTUnwrap(defaultJob.project))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unmodifiedApp.appendingPathComponent("Contents/Resources/AppIcon.icns").path))
        XCTAssertTrue(model.branding.removeIcon(projectId: mac.id, appearanceKey: macTarget.appearanceKey))
        model.projects.update(mac.id) {
            $0.setBundleIcon(false, for: macTarget)
            $0.setAppIconSource("DistributionIcon", for: macTarget)
        }
        let missingTarget = BuildRequest(projectId: mac.id, scheme: "Fixture", targetSelection: "deleted-application-target",
                                         destination: .macOS, distribution: macRequest.distribution)
        try model.submitWorkflow(missingTarget)
        let missingTargetDeadline = Date().addingTimeInterval(20)
        while Date() < missingTargetDeadline,
              model.buildQueue.state.jobs.contains(where: { $0.id == missingTarget.id && ["queued", "running"].contains($0.state) }) {
            model.buildQueue.tick()
            try await Task.sleep(for: .milliseconds(100))
        }
        let failedPreflight = try XCTUnwrap(model.buildQueue.state.jobs.first { $0.id == missingTarget.id })
        XCTAssertEqual(failedPreflight.state, "failed")
        XCTAssertEqual(failedPreflight.packagePhase, "skipped")
        XCTAssertNil(failedPreflight.artifactPath)
        let preflightHistory = try XCTUnwrap(BuildHistoryStore().builds.first { $0.requestID == missingTarget.id })
        XCTAssertEqual(preflightHistory.status, .failed)
        XCTAssertTrue(preflightHistory.log?.contains("Choose the application target produced by this scheme and configuration.") == true)
        try AppIconCatalog.reset(backup)
        XCTAssertEqual(try Data(contentsOf: manifest), originalManifest)
        XCTAssertEqual(try Data(contentsOf: icon.appendingPathComponent("Icon.png")), originalIcon)
        XCTAssertTrue(generated.allSatisfy { !FileManager.default.fileExists(atPath: $0.url.path) })
        try await verifyScheduledMacBuild(model: model, project: mac, cli: cli, root: root,
                                          useLaunchd: environment["BUILDLUME_QA_RUN_SCHEDULED_JOB"] == "1")

        let cancel = BuildRequest(projectId: mac.id, scheme: "Fixture", outputDirectory: root.appendingPathComponent("Cancelled").path)
        try model.buildQueue.submit(cancel)
        model.buildQueue.tick()
        let observePhase = model.engine.onPhaseChanged
        model.engine.onPhaseChanged = { phase in
            observePhase?(phase)
            guard phase == .compiling else { return }
            XCTAssertNil(model.activeWorkflowID)
            do { try model.cancelBuildRequest(cancel.id) }
            catch { XCTFail("Could not cancel the running Xcode fixture: \(error.localizedDescription)") }
        }
        defer { model.engine.onPhaseChanged = observePhase }
        let cancelDeadline = Date().addingTimeInterval(15)
        while Date() < cancelDeadline,
              model.buildQueue.state.jobs.first(where: { $0.id == cancel.id })?.finishedAt == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let cancelled = try XCTUnwrap(model.buildQueue.state.jobs.first { $0.id == cancel.id })
        XCTAssertEqual(cancelled.state, "cancelled")
        XCTAssertNil(cancelled.artifactPath)
        XCTAssertEqual(model.history.builds.first { $0.requestID == cancel.id }?.status, .cancelled)
    }

    private func verifyScheduledMacBuild(model: AppModel, project: Project, cli: URL, root: URL,
                                         useLaunchd: Bool) async throws {
        model.projects.update(project.id) {
            $0.selectedScheme = "Fixture"
            $0.destination = .macOS
            $0.detectedPlatform = .macOS
            $0.exportFormat = .appZip
        }
        let output = root.appendingPathComponent("Scheduled Output", isDirectory: true)
        model.settings.settings.outputURL = output
        model.settings.settings.validateICloudOutput = false
        try Data(contentsOf: cli).write(to: AppPaths.supportURL.appendingPathComponent("iosbuild.py"), options: .atomic)
        let script = root.appendingPathComponent("Scheduled Fixture.sh")
        try ScriptGenerator.generateScheduledBuildScript(for: project, launchApp: false)
            .write(to: script, atomically: true, encoding: .utf8)
        if useLaunchd {
            let label = "org.example.buildlume.schedule-fixture." + UUID().uuidString
            let domain = "gui/\(getuid())"
            let agent = root.appendingPathComponent("FixtureLaunchAgent.plist")
            let configuration: [String: Any] = ["Label": label, "ProgramArguments": ["/bin/sh", script.path],
                                                  "RunAtLoad": false, "StartInterval": 5]
            try PropertyListSerialization.data(fromPropertyList: configuration, format: .xml, options: 0).write(to: agent)
            do {
                for try await _ in ShellRunner.stream(command: "/bin/launchctl",
                    arguments: ["bootstrap", domain, agent.path]) {}
                let deadline = Date().addingTimeInterval(30)
                while Date() < deadline, try pendingRequests(in: model.buildQueue).isEmpty {
                    try await Task.sleep(for: .milliseconds(100))
                }
                for try await _ in ShellRunner.stream(command: "/bin/launchctl",
                    arguments: ["bootout", domain + "/" + label]) {}
            } catch {
                _ = try? await ShellRunner.collect(command: "/bin/launchctl", arguments: ["bootout", domain + "/" + label])
                throw error
            }
        } else {
            for try await _ in ShellRunner.stream(command: "/bin/sh", arguments: [script.path]) {}
        }

        let requests = try pendingRequests(in: model.buildQueue)
        XCTAssertEqual(requests.count, 1)
        let input = try XCTUnwrap(requests.first)
        let request = try JSONDecoder().decode(BuildRequest.self, from: Data(contentsOf: input))
        XCTAssertEqual(request.projectId, project.id)
        XCTAssertEqual(request.installOnDevice, true)
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            model.buildQueue.tick()
            if let job = model.buildQueue.state.jobs.first(where: { $0.id == request.id }), job.finishedAt != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let job = try XCTUnwrap(model.buildQueue.state.jobs.first { $0.id == request.id })
        XCTAssertEqual(job.state, "succeeded", job.error ?? "")
        XCTAssertEqual(job.installResult, "Skipped: installation requires an iOS device build.")
        let artifact = try XCTUnwrap(job.artifactPath)
        XCTAssertTrue(URL(fileURLWithPath: artifact).pathComponents.starts(with: output.pathComponents))
        let entries = try await ShellRunner.collect(command: "/usr/bin/unzip", arguments: ["-Z1", artifact])
        XCTAssertTrue(entries.contains("Custom Notes.app/Contents/MacOS/Fixture"))
        if useLaunchd { print("Disposable launchd timer produced and packaged the scheduled macOS build.") }
    }

    private func pendingRequests(in queue: BuildQueue) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: queue.inbox, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
    }

}
