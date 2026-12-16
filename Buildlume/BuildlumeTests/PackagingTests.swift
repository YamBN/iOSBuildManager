import XCTest
@testable import Buildlume

final class IPAPackagerTests: XCTestCase {
    func testFailedMacZipKeepsExistingPackageAndLatestCopy() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("mac-export-tests-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let oldBytes = Data("previous package".utf8)
        let output = tmp.appendingPathComponent("Sample-1-1.zip")
        let latest = tmp.appendingPathComponent("latest.zip")
        try oldBytes.write(to: output)
        try oldBytes.write(to: latest)
        do {
            _ = try await MacPackager.export(format: .appZip, appURL: tmp.appendingPathComponent("Missing.app"),
                appName: "Sample", version: "1", buildNumber: "1", outputFolder: tmp, keepLatest: true)
            XCTFail("The archive tool must reject a missing source bundle.")
        } catch {
            XCTAssertEqual(try Data(contentsOf: output), oldBytes)
            XCTAssertEqual(try Data(contentsOf: latest), oldBytes)
            XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: tmp.path)), ["Sample-1-1.zip", "latest.zip"])
        }
    }

    func testMacDiskImagePassesNativeVerification() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("dmg-export-tests-" + UUID().uuidString, isDirectory: true)
        let app = tmp.appendingPathComponent("Sample.app", isDirectory: true)
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        try Data("fixture app binary".utf8).write(to: app.appendingPathComponent("Sample"))
        let output = tmp.appendingPathComponent("out", isDirectory: true)
        let image = try await MacPackager.export(format: .dmg, appURL: app, appName: "Sample",
            version: "1", buildNumber: "1", outputFolder: output, keepLatest: true)
        for try await _ in ShellRunner.stream(command: "/usr/bin/hdiutil", arguments: ["verify", image.path]) {}
        XCTAssertEqual(image.lastPathComponent, "Sample-1-1.dmg")
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: output.path)), ["Sample-1-1.dmg", "latest.dmg"])
        XCTAssertTrue(try Data(contentsOf: image) == Data(contentsOf: output.appendingPathComponent("latest.dmg")))
    }

    func testPackCreatesVersionedIPAAndLatest() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("ipa-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        // Fake built .app bundle.
        let appDir = tmp.appendingPathComponent("Demo.app", isDirectory: true)
        try fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        try Data("fake binary".utf8).write(to: appDir.appendingPathComponent("Demo"))

        let output = tmp.appendingPathComponent("out", isDirectory: true)
        let ipa = try await IPAPackager.pack(
            appURL: appDir,
            appName: "Demo",
            version: "1.2.3",
            buildNumber: "45",
            outputFolder: output,
            keepLatest: true
        )

        XCTAssertEqual(ipa.lastPathComponent, "Demo-1.2.3-45.ipa")
        XCTAssertTrue(fm.fileExists(atPath: ipa.path))
        XCTAssertGreaterThan(IPAPackager.fileSize(at: ipa), 0)
        XCTAssertTrue(fm.fileExists(atPath: output.appendingPathComponent("latest.ipa").path))
    }

    @MainActor
    func testDevicePackageUsesExactArchivedAppAndRejectsChangedBytes() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("Sample.app", isDirectory: true)
        try fm.createDirectory(at: app, withIntermediateDirectories: true)
        let binary = app.appendingPathComponent("Sample")
        let original = Data("original build".utf8)
        try original.write(to: binary)
        try fm.createSymbolicLink(atPath: app.appendingPathComponent("Sample Link").path, withDestinationPath: "Sample")
        let output = root.appendingPathComponent("Builds", isDirectory: true)
        let artifact = try await IPAPackager.pack(appURL: app, appName: "Sample", version: "1", buildNumber: "1",
                                                 outputFolder: output, keepLatest: false)
        try Data("next build".utf8).write(to: binary)
        let archived = try await IPAPackager.withDeviceApp(in: artifact, expectedSHA256: nil) { app, digest in
            XCTAssertEqual(try Data(contentsOf: app.appendingPathComponent("Sample")), original)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: app.appendingPathComponent("Sample Link").path), "Sample")
            return (app, digest)
        }
        XCTAssertFalse(fm.fileExists(atPath: archived.0.path))
        let retry = try await IPAPackager.withDeviceApp(in: artifact, expectedSHA256: archived.1) { _, digest in digest }
        XCTAssertEqual(retry, archived.1)

        // Repacking the same version replaces the package and changes its retry checksum.
        _ = try await IPAPackager.pack(appURL: app, appName: "Sample", version: "1", buildNumber: "1",
                                      outputFolder: output, keepLatest: false)
        do {
            try await IPAPackager.withDeviceApp(in: artifact, expectedSHA256: archived.1) { _, _ in
                XCTFail("Changed bytes must not reach the installer.")
            }
            XCTFail("A replaced package must be rejected.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no longer matches"))
        }
    }

    func testSpacesInAppNameAreSanitized() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("ipa-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let appDir = tmp.appendingPathComponent("My App.app", isDirectory: true)
        try fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: appDir.appendingPathComponent("My App"))

        let output = tmp.appendingPathComponent("out", isDirectory: true)
        let ipa = try await IPAPackager.pack(
            appURL: appDir,
            appName: "My App",
            version: "1.0",
            buildNumber: "1",
            outputFolder: output,
            keepLatest: false
        )

        XCTAssertEqual(ipa.lastPathComponent, "My_App-1.0-1.ipa")
        XCTAssertFalse(fm.fileExists(atPath: output.appendingPathComponent("latest.ipa").path))
    }
}
