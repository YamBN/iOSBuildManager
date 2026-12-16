import Darwin
import AppKit
import Foundation
import Security
import XCTest
@testable import Buildlume

final class WorkspaceTests: XCTestCase {
    func testProvisioningImportPreservesBytesAndRejectsConflictsAcrossXcodeFolders() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appendingPathComponent("Current", isDirectory: true)
        let legacy = root.appendingPathComponent("Legacy", isDirectory: true)
        let id = UUID()
        let certificate = root.appendingPathComponent("Signer.pem")
        let key = root.appendingPathComponent("Key.pem")
        func openssl(_ arguments: [String]) async throws {
            for try await _ in ShellRunner.stream(command: "/usr/bin/openssl", arguments: arguments) {}
        }
        try await openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                           "-subj", "/CN=Buildlume Profile Fixture", "-keyout", key.path, "-out", certificate.path])
        func signProfile(_ name: String, expires: Date) async throws -> URL {
            let payload = root.appendingPathComponent(name + ".plist")
            let bytes = try PropertyListSerialization.data(fromPropertyList: [
                "Name": name, "UUID": id.uuidString, "TeamIdentifier": ["ABCD123456"],
                "ExpirationDate": expires
            ], format: .xml, options: 0)
            try bytes.write(to: payload)
            let signed = root.appendingPathComponent(name + ".mobileprovision")
            try await openssl(["smime", "-sign", "-nodetach", "-binary", "-in", payload.path,
                               "-signer", certificate.path, "-inkey", key.path, "-outform", "DER", "-out", signed.path])
            return signed
        }
        let original = try await signProfile("Original", expires: Date(timeIntervalSinceNow: 3600))
        let expected = try Data(contentsOf: original)
        let legacyFirst = try await ProvisioningProfileStore.install(from: original, xcodeMajor: 15,
                                                                     currentDirectory: current, legacyDirectory: legacy)
        XCTAssertEqual(legacyFirst, .installed)
        let legacyCopy = legacy.appendingPathComponent(id.uuidString + ".mobileprovision")
        XCTAssertEqual(try Data(contentsOf: legacyCopy), expected)
        let modernFirst = try await ProvisioningProfileStore.install(from: original, xcodeMajor: 16,
                                                                     currentDirectory: current, legacyDirectory: legacy)
        XCTAssertEqual(modernFirst, .installed)
        let modernCopy = current.appendingPathComponent(id.uuidString + ".mobileprovision")
        XCTAssertEqual(try Data(contentsOf: modernCopy), expected)
        let repeated = try await ProvisioningProfileStore.install(from: original, xcodeMajor: 16,
                                                                  currentDirectory: current, legacyDirectory: legacy)
        XCTAssertEqual(repeated, .alreadyInstalled)
        let racingDirectory = root.appendingPathComponent("Concurrent", isDirectory: true)
        async let first = ProvisioningProfileStore.install(from: original, xcodeMajor: 16,
                                                           currentDirectory: racingDirectory, legacyDirectory: legacy)
        async let second = ProvisioningProfileStore.install(from: original, xcodeMajor: 16,
                                                            currentDirectory: racingDirectory, legacyDirectory: legacy)
        let concurrent = try await [first, second]
        XCTAssertEqual(concurrent.filter { $0 == .installed }.count, 1)
        XCTAssertEqual(concurrent.filter { $0 == .alreadyInstalled }.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: racingDirectory.path),
                       [id.uuidString + ".mobileprovision"])

        let different = try await signProfile("Different", expires: Date(timeIntervalSinceNow: 3600))
        let alias = legacy.appendingPathComponent("Renamed.mobileprovision")
        try FileManager.default.copyItem(at: different, to: alias)
        do {
            _ = try await ProvisioningProfileStore.install(from: original, xcodeMajor: 16,
                                                            currentDirectory: current, legacyDirectory: legacy)
            XCTFail("An aliased conflicting profile in the legacy directory must be detected.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("same identifier"))
        }
        XCTAssertEqual(try Data(contentsOf: modernCopy), expected)
        XCTAssertEqual(try Data(contentsOf: legacyCopy), expected)
        XCTAssertEqual(try Data(contentsOf: alias), try Data(contentsOf: different))
        let expired = try await signProfile("Expired", expires: Date(timeIntervalSinceNow: -3600))
        do {
            _ = try await ProvisioningProfileStore.install(from: expired, xcodeMajor: 16,
                                                            currentDirectory: current, legacyDirectory: legacy)
            XCTFail("An expired profile must be rejected before installation.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("unexpired"))
        }
    }

    func testSigningImportDecodesCertificateAndInstallsIdentityInTemporaryKeychain() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let certificate = root.appendingPathComponent("Fixture.pem")
        let privateKey = root.appendingPathComponent("Key.pem")
        let identity = root.appendingPathComponent("Fixture.p12")
        let passwordFile = root.appendingPathComponent("passphrase")
        let password = UUID().uuidString
        XCTAssertTrue(FileManager.default.createFile(atPath: passwordFile.path, contents: Data(password.utf8),
                                                     attributes: [.posixPermissions: 0o600]))
        func openssl(_ arguments: [String]) async throws {
            for try await _ in ShellRunner.stream(command: "/usr/bin/openssl", arguments: arguments) {}
        }
        try await openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                           "-subj", "/CN=Buildlume Fixture", "-keyout", privateKey.path, "-out", certificate.path])
        try await openssl(["pkcs12", "-export", "-inkey", privateKey.path, "-in", certificate.path,
                           "-out", identity.path, "-passout", "file:" + passwordFile.path])
        let certificates = try CertificateStore.importItems(from: certificate, into: nil)
        XCTAssertEqual(certificates.map { CFGetTypeID($0) }, [SecCertificateGetTypeID()])
        XCTAssertThrowsError(try CertificateStore.importItems(from: privateKey, into: nil))
        XCTAssertThrowsError(try CertificateStore.importItems(from: identity, into: nil, passphrase: UUID().uuidString))
        let path = root.appendingPathComponent("ImportFixture.keychain-db").path
        var temporaryKeychain: SecKeychain?
        let keychainPassword = Data(UUID().uuidString.utf8)
        let created = keychainPassword.withUnsafeBytes {
            SecKeychainCreate(path, UInt32($0.count), $0.baseAddress, false, nil, &temporaryKeychain)
        }
        XCTAssertEqual(created, errSecSuccess)
        let keychain = try XCTUnwrap(temporaryKeychain)
        defer { XCTAssertEqual(SecKeychainDelete(keychain), errSecSuccess) }
        _ = try CertificateStore.importItems(from: identity, into: keychain, passphrase: password)
        var result: CFTypeRef?
        let query = [kSecClass: kSecClassIdentity, kSecMatchSearchList: [keychain], kSecReturnRef: true] as CFDictionary
        XCTAssertEqual(SecItemCopyMatching(query, &result), errSecSuccess)
        let imported = try XCTUnwrap(result)
        XCTAssertEqual(CFGetTypeID(imported), SecIdentityGetTypeID())
    }

    func testShellRunnerDrainsProcessOutputInOrderThroughEOF() async throws {
        let script = "import sys; sys.stdout.write(''.join(f'row {i} — output\\n' for i in range(4096)) + 'final line')"
        let expected = (0..<4096).map { "row \($0) — output" } + ["final line"]
        for _ in 0..<4 {
            let lines = try await ShellRunner.collect(command: "/usr/bin/python3", arguments: ["-c", script])
            XCTAssertTrue(lines == expected, "The process output must arrive in order, including its final line.")
        }
    }

    @MainActor
    func testArtifactSnapshotSurvivesOriginalReplacementAndIsCleanedUp() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("Original.zip")
        let alias = root.appendingPathComponent("Shared.zip")
        let originalBytes = Data("first package".utf8)
        try originalBytes.write(to: original)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original)
        let staged = try await DistributionService.withArtifactSnapshot(alias) { privateCopy in
            XCTAssertEqual(privateCopy.lastPathComponent, "Shared.zip")
            try Data("replacement".utf8).write(to: original, options: .atomic)
            XCTAssertEqual(try Data(contentsOf: privateCopy), originalBytes)
            return privateCopy
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.deletingLastPathComponent().path))
    }

    func testResolvedTargetsUseTargetAndConfigurationInsteadOfProjectDefaults() throws {
        let data = """
        [
          {"target":"Sample","buildSettings":{"CONFIGURATION":"Release","PRODUCT_NAME":"Sample Product",
            "GENERATE_INFOPLIST_FILE":"YES",
            "INFOPLIST_KEY_CFBundleDisplayName":"$(PRODUCT_NAME)","PRODUCT_BUNDLE_IDENTIFIER":"org.example.sample",
            "FULL_PRODUCT_NAME":"Sample.app","DEVELOPMENT_TEAM":"TEAMAAAAAA","PLATFORM_NAME":"iphoneos",
            "ASSETCATALOG_COMPILER_APPICON_NAME":"PrimaryIcon","MARKETING_VERSION":"3.2","CURRENT_PROJECT_VERSION":"17"}},
          {"target":"Sample Extension","buildSettings":{"CONFIGURATION":"Release","PRODUCT_NAME":"Extension",
            "FULL_PRODUCT_NAME":"Sample.appex","DEVELOPMENT_TEAM":"TEAMBBBBBB","PLATFORM_NAME":"iphoneos"}}
        ]
        """
        let rows = try XcodeBuildService.parseResolvedTargets(data)
        XCTAssertEqual(rows.first?.displayName, "Sample Product")
        XCTAssertEqual(rows.first?.iconName, "PrimaryIcon")
        XCTAssertEqual(rows.first?.marketingVersion, "3.2")
        XCTAssertEqual(rows.first?.buildNumber, "17")
        XCTAssertEqual(rows.map(\.team), ["TEAMAAAAAA", "TEAMBBBBBB"])
        XCTAssertEqual(rows.filter(\.isApplication).map(\.target), ["Sample"])
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
    }

    func testMetadataFollowsGeneratedAndSourceInfoPlistPrecedence() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = root.appendingPathComponent("Fixture.plist")
        let source: [String: Any] = [
            "CFBundleDisplayName": "${LABEL} $(PRODUCT_NAME)",
            "CFBundleName": "Source Name",
            "CFBundleIdentifier": "org.example.source",
            "CFBundleShortVersionString": "6.8",
            "CFBundleVersion": "42",
            "CFBundleIcons": ["CFBundlePrimaryIcon": ["CFBundleIconName": "LegacyPrimary"]]
        ]
        XCTAssertTrue(BuildBrandingService.writePlist(source, to: plist))
        var target = ResolvedTarget(target: "Fixture", settings: [
            "SRCROOT": root.path, "INFOPLIST_FILE": "$(METADATA_FILE)", "METADATA_FILE": plist.lastPathComponent,
            "PRODUCT_NAME": "Résumé", "LABEL": "$(LABEL_WORD)", "LABEL_WORD": "Source",
            "PRODUCT_BUNDLE_IDENTIFIER": "org.example.settings", "MARKETING_VERSION": "3.1", "CURRENT_PROJECT_VERSION": "7",
            "INFOPLIST_KEY_CFBundleDisplayName": "Generated Display", "GENERATE_INFOPLIST_FILE": "YES"
        ])
        XCTAssertEqual(target.displayName, "Generated Display")
        XCTAssertEqual(target.bundleIdentifier, "org.example.settings")
        XCTAssertEqual(target.marketingVersion, "3.1")
        XCTAssertEqual(target.buildNumber, "7")
        XCTAssertEqual(target.iconName, "LegacyPrimary")
        target.settings["GENERATE_INFOPLIST_FILE"] = "NO"
        XCTAssertEqual(target.displayName, "Source Résumé")
        XCTAssertEqual(target.bundleIdentifier, "org.example.source")
        XCTAssertEqual(target.marketingVersion, "6.8")
        XCTAssertEqual(target.buildNumber, "42")
        target.settings["LABEL_WORD"] = "$(LABEL)"
        XCTAssertEqual(target.displayName, "Source Name")
        target.settings["LABEL_WORD"] = "Source"
        target.settings["INFOPLIST_EXPAND_BUILD_SETTINGS"] = "NO"
        XCTAssertEqual(target.displayName, "Source Name")
    }

    func testLocalizedNameUsesOnlyTheSelectedTargetsVariantGroup() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("Fixture.xcodeproj", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try """
        { rootObject = Project; objects = {
            Project = { isa = PBXProject; developmentRegion = en; };
            Main = { isa = PBXNativeTarget; name = Main; buildPhases = (Resources); };
            Other = { isa = PBXNativeTarget; name = Other; buildPhases = (); };
            Root = { isa = PBXGroup; children = (Folder); sourceTree = "<group>"; };
            Folder = { isa = PBXGroup; path = App; children = (Names); sourceTree = "<group>"; };
            Names = { isa = PBXVariantGroup; name = InfoPlist.strings; children = (French); sourceTree = "<group>"; };
            French = { isa = PBXFileReference; name = fr; path = fr.lproj/InfoPlist.strings; sourceTree = "<group>"; };
            Resources = { isa = PBXResourcesBuildPhase; files = (UseNames); };
            UseNames = { isa = PBXBuildFile; fileRef = Names; };
        }; }
        """.write(to: project.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)
        let locale = root.appendingPathComponent("App/fr.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: locale, withIntermediateDirectories: true)
        let table = locale.appendingPathComponent("InfoPlist.strings")
        try #""CFBundleDisplayName" = "Carnet";"#.write(to: table, atomically: true, encoding: .utf16)
        var target = ResolvedTarget(target: "Main", settings: [
            "SRCROOT": root.path, "PROJECT_FILE_PATH": project.path, "FULL_PRODUCT_NAME": "Fixture.app",
            "PRODUCT_NAME": "Fixture", "GENERATE_INFOPLIST_FILE": "YES",
            "INFOPLIST_KEY_CFBundleDisplayName": "Base Fixture"
        ])
        XCTAssertEqual(target.localizedDisplayName(preferences: ["fr-CA"]), .init(value: "Carnet", language: "fr"))
        XCTAssertNil(target.localizedDisplayName(preferences: ["de"]))
        try #""CFBundleName" = "Carnet";"#.write(to: table, atomically: true, encoding: .utf8)
        XCTAssertNil(target.localizedDisplayName(preferences: ["fr"]))
        target.settings.removeValue(forKey: "INFOPLIST_KEY_CFBundleDisplayName")
        XCTAssertEqual(target.localizedDisplayName(preferences: ["fr"]), .init(value: "Carnet", language: "fr"))
        target.target = "Other"
        XCTAssertNil(target.localizedDisplayName(preferences: ["fr"]))
    }

    func testManualSigningAvailabilityUsesTargetPlatformAndProfileCertificate() throws {
        let payload: [String: Any] = [
            "Name": "Fixture Development",
            "UUID": "A9A34BD2-852C-4A68-ABC0-9102AC120ACD",
            "TeamIdentifier": ["TEAMAAAAAA"],
            "Platform": ["iOS"],
            "ExpirationDate": Date(timeIntervalSinceNow: 86_400),
            "DeveloperCertificates": [Data("abc".utf8)],
            "Entitlements": ["application-identifier": "LEGACYPFX1.org.example.*", "get-task-allow": true]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
        let profile = try ProvisioningProfileStore.parsePayload(data, fileURL: URL(fileURLWithPath: "/Fixture.mobileprovision"))
        let identity = SigningIdentity(hash: "A9993E364706816ABA3E25717850C26C9CD0D89D", name: "Apple Development: Fixture",
                                       expirationDate: nil, certificateTeamID: "TEAMAAAAAA")
        let unrelatedIdentity = SigningIdentity(hash: "0000000000000000000000000000000000000000",
            name: "Apple Development: Fixture (second certificate)", expirationDate: nil, certificateTeamID: "TEAMAAAAAA")
        var target = ResolvedTarget(target: "Fixture", settings: [
            "CODE_SIGN_STYLE": "Manual", "CODE_SIGN_IDENTITY": "Apple Development",
            "PROVISIONING_PROFILE_SPECIFIER": "Fixture Development", "DEVELOPMENT_TEAM": "TEAMAAAAAA",
            "PLATFORM_NAME": "iphoneos", "PRODUCT_BUNDLE_IDENTIFIER": "org.example.sample"
        ])
        XCTAssertEqual(target.signingAvailability(profiles: [profile], identities: [identity]),
                       "Local identity and profile match · signed build verification pending")
        XCTAssertEqual(target.signingAvailability(profiles: [profile], identities: [unrelatedIdentity]),
                       "Configured profile does not include a matching local identity")
        var incompleteProfile = profile
        incompleteProfile.certificateFingerprints = nil
        XCTAssertEqual(target.signingAvailability(profiles: [incompleteProfile], identities: [identity]),
                       "Configured profile certificate membership unavailable")
        target.settings["PLATFORM_NAME"] = "iphonesimulator"
        XCTAssertTrue(target.matchingProfiles([profile], team: identity.teamId ?? "").isEmpty)
        XCTAssertEqual(target.signingAvailability(profiles: [profile], identities: [identity]), "iOS Simulator build")
        target.settings["PLATFORM_NAME"] = "macosx"
        XCTAssertEqual(target.signingAvailability(profiles: [profile], identities: [identity]),
                       "Configured profile unavailable for this target")
        var macPayload = payload
        macPayload["Platform"] = ["OSX"]
        macPayload["Entitlements"] = ["com.apple.application-identifier": "LEGACYPFX1.org.example.*",
                                      "com.apple.security.get-task-allow": true]
        let macData = try PropertyListSerialization.data(fromPropertyList: macPayload, format: .binary, options: 0)
        let macProfile = try ProvisioningProfileStore.parsePayload(macData, fileURL: URL(fileURLWithPath: "/Fixture.provisionprofile"))
        XCTAssertEqual(macProfile.kind, .development)
        XCTAssertEqual(target.signingAvailability(profiles: [macProfile], identities: [identity]),
                       "Local identity and profile match · signed build verification pending")
        target.settings["PLATFORM_NAME"] = "iphoneos"
        target.settings["CODE_SIGN_IDENTITY"] = "Apple Distribution"
        XCTAssertEqual(target.signingAvailability(profiles: [profile], identities: [identity]),
                       "No valid local identity matches the target settings")
        target.settings["CODE_SIGNING_ALLOWED"] = "NO"
        XCTAssertEqual(target.signingAvailability(profiles: [profile], identities: [identity]),
                       "Signing disabled by build settings")
    }

    func testEmbeddedIOSProfileChecksTheSignedAppCertificateAndSelectedDevice() throws {
        let team = "TEAMAAAAAA"
        let bundleID = "org.example.fixture"
        let device = "fixture-device-one"
        let certificate = Data("synthetic public certificate".utf8)
        let expiration = Date(timeIntervalSinceNow: 86_400)
        let payload: [String: Any] = [
            "TeamIdentifier": [team], "Platform": ["iOS"], "ExpirationDate": expiration,
            "DeveloperCertificates": [certificate], "ProvisionedDevices": [device.uppercased()],
            "Entitlements": ["application-identifier": "LEGACYPFX1.org.example.*", "get-task-allow": true]
        ]
        let signing = XcodeBuildService.SigningInformation(certificate: certificate, timestamped: false,
            teamID: team, applicationIdentifier: "LEGACYPFX1." + bundleID)
        let url = URL(fileURLWithPath: "/Fixture.app/embedded.mobileprovision")
        func validate(_ fields: [String: Any], deviceID: String = device,
                      signature: XcodeBuildService.SigningInformation = signing) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
            try ProvisioningProfileStore.validateEmbeddedPayload(data, fileURL: url, bundleID: bundleID,
                                                                 deviceID: deviceID, signing: signature)
        }
        XCTAssertNoThrow(try validate(payload))
        XCTAssertThrowsError(try validate(payload, deviceID: "fixture-device-two")) {
            XCTAssertTrue($0.localizedDescription.contains("selected device"))
        }
        var differentSigner = signing
        differentSigner.applicationIdentifier = "OTHERPREF1." + bundleID
        XCTAssertThrowsError(try validate(payload, signature: differentSigner)) {
            XCTAssertTrue($0.localizedDescription.contains("application identifier"))
        }
        var mismatched = payload
        mismatched["DeveloperCertificates"] = [Data("a different public certificate".utf8)]
        XCTAssertThrowsError(try validate(mismatched)) {
            XCTAssertTrue($0.localizedDescription.contains("signing certificate"))
        }
        var expired = payload
        expired["ExpirationDate"] = Date(timeIntervalSinceNow: -60)
        XCTAssertThrowsError(try validate(expired)) {
            XCTAssertTrue($0.localizedDescription.contains("expired"))
        }
        var distribution = payload
        distribution.removeValue(forKey: "ProvisionedDevices")
        distribution["Entitlements"] = ["application-identifier": "LEGACYPFX1.org.example.*"]
        XCTAssertThrowsError(try validate(distribution)) {
            XCTAssertTrue($0.localizedDescription.contains("App Store"))
        }
        distribution["ProvisionsAllDevices"] = true
        XCTAssertNoThrow(try validate(distribution, deviceID: "fixture-device-two"))
    }

    func testScannerSkipsDependenciesAndNestedWorkspaceMetadataAndStopsEarly() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["One.xcodeproj/project.xcworkspace", "Two.xcworkspace", "node_modules/Hidden.xcodeproj", "Another"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try Data().write(to: root.appendingPathComponent("Another/Package.swift"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Link.xcodeproj"),
                                                 withDestinationURL: root.appendingPathComponent("One.xcodeproj"))
        var projects: [DiscoveredProject] = []
        ProjectDiscovery.walk([root, root], cancelled: { false }) { event in
            if case .found(let project) = event { projects.append(project) }
        }
        XCTAssertEqual(Set(projects.map(\.name)), ["One", "Two", "Another"])
        XCTAssertEqual(projects.count, 3)

        var count = 0
        ProjectDiscovery.walk([root], cancelled: { count > 0 }) { event in
            if case .found = event { count += 1 }
        }
        XCTAssertEqual(count, 1)
    }

    func testScannerHandlesNonDirectoryAndMissingRoot() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Plain File")
        try Data().write(to: file)
        var denied = 0
        var results = 0
        ProjectDiscovery.walk([file, root.appendingPathComponent("Missing")], cancelled: { false }) {
            switch $0 {
            case .found: results += 1
            case .progress(_, let failures): denied = failures
            }
        }
        XCTAssertEqual(results, 0)
        XCTAssertGreaterThan(denied, 0)
    }

    func testScannerVisitsOverlappingSelectionsOnceAndFindsProjectsInSourceLibraryFolders() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: library.appendingPathComponent("Sample.xcworkspace"),
                                                withIntermediateDirectories: true)
        try Data().write(to: library.appendingPathComponent("Package.swift"))

        func result(for roots: [URL]) -> (names: [String], visited: Int, denied: Int) {
            var result: (names: [String], visited: Int, denied: Int) = ([], 0, 0)
            ProjectDiscovery.walk(roots, cancelled: { false }) { event in
                switch event {
                case .found(let project): result.names.append(project.name)
                case .progress(let visited, let denied): (result.visited, result.denied) = (visited, denied)
                }
            }
            return result
        }
        let once = result(for: [root])
        let overlapping = result(for: [library, root, library])
        XCTAssertEqual(once.names.sorted(), ["Library", "Sample"])
        XCTAssertEqual(overlapping.names.sorted(), once.names.sorted())
        XCTAssertEqual(overlapping.visited, once.visited)
        XCTAssertEqual(overlapping.denied, 0)
    }

    @MainActor
    func testCheckoutScanFindsNestedProjectsAndRegistersOnlyTheSelectedCandidate() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let checkout = root.appendingPathComponent("Checkouts/Example", isDirectory: true)
        for entry in [
            "Apps/Example.xcodeproj/project.xcworkspace", "Apps/Mobile.xcworkspace",
            "Tools", "SourcePackages/checkouts/Dependency/Hidden.xcodeproj", ".git/Metadata.xcodeproj"
        ] {
            try fm.createDirectory(at: checkout.appendingPathComponent(entry), withIntermediateDirectories: true)
        }
        let outside = root.appendingPathComponent("Outside.xcodeproj")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: checkout.appendingPathComponent("Alias.xcodeproj"), withDestinationURL: outside)
        try Data("// Test manifest".utf8).write(to: checkout.appendingPathComponent("Tools/Package.swift"))
        var found: [DiscoveredProject] = []
        for await event in ProjectDiscovery.scan([checkout]) {
            if case .found(let project) = event { found.append(project) }
        }
        XCTAssertEqual(found.map(\.name).sorted(), ["Example", "Mobile", "Tools"])
        let model = AppModel()
        let count = model.projects.projects.count
        let choice = try XCTUnwrap(found.first { $0.kind == .xcworkspace })
        let registered = try XCTUnwrap(model.addProject(from: choice.url))
        XCTAssertEqual(model.selectedProjectId, registered.id)
        XCTAssertEqual(model.projects.projects.count, count + 1)
        XCTAssertEqual(model.addProject(from: choice.url)?.id, registered.id)
        XCTAssertNil(model.addProject(from: checkout.appendingPathComponent("Missing.xcodeproj")))
        XCTAssertEqual(model.projects.projects.count, count + 1)
    }

    @MainActor
    func testRegistrationReusesLegacyAliasesAndResolvesPackageManifestToItsFolder() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let project = root.appendingPathComponent("Sample.xcodeproj")
        let workspace = root.appendingPathComponent("Sample.xcworkspace")
        let alias = root.appendingPathComponent("Alias.xcodeproj")
        let package = root.appendingPathComponent("Tool")
        for directory in [project, workspace, package] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: alias, withDestinationURL: project)
        let manifest = package.appendingPathComponent("Package.swift")
        try Data("// Synthetic manifest".utf8).write(to: manifest)

        let model = AppModel()
        let saved = Project(name: "Legacy Registration", path: alias.path, isWorkspace: false)
        model.projects.upsert(saved)
        let count = model.projects.projects.count
        XCTAssertEqual(model.addProject(from: project)?.id, saved.id)
        XCTAssertEqual(model.addProject(from: alias)?.id, saved.id)
        XCTAssertEqual(model.projects.project(with: saved.id)?.path, alias.path)
        XCTAssertEqual(model.projects.projects.count, count)

        let workspaceRegistration = try XCTUnwrap(model.addProject(from: workspace))
        XCTAssertNotEqual(workspaceRegistration.id, saved.id)
        let tool = try XCTUnwrap(model.addProject(from: manifest))
        XCTAssertEqual(model.addProject(from: package)?.id, tool.id)
        XCTAssertEqual(model.projects.projects.count, count + 2)
        let discovery = DiscoveredProject(url: manifest, kind: .swiftPackage)
        XCTAssertEqual(ProjectDiscovery.pathKey(for: discovery.registrationURL), ProjectDiscovery.pathKey(for: tool.fileURL))
    }

    func testScannerKeepsAccessibleResultsAfterPermissionFailure() throws {
        try XCTSkipIf(geteuid() == 0, "A root process can read directories with these fixture permissions.")
        let root = try temporaryDirectory()
        let fm = FileManager.default
        let inaccessible = root.appendingPathComponent("Unreadable", isDirectory: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: inaccessible.path)
            try? fm.removeItem(at: root)
        }
        try fm.createDirectory(at: inaccessible.appendingPathComponent("Hidden.xcodeproj"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("Accessible.xcodeproj"), withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: inaccessible.path)
        var names: [String] = []
        var denied = 0
        ProjectDiscovery.walk([root], cancelled: { false }) { event in
            switch event {
            case .found(let project): names.append(project.name)
            case .progress(_, let failures): denied = failures
            }
        }
        XCTAssertEqual(names, ["Accessible"])
        XCTAssertGreaterThan(denied, 0)
    }

    func testSigningPreviewUpdatesOnlySelectedConfigurationAndSDK() throws {
        let original = Data("""
        {
            objects = {
                AAAABBBBCCCCDDDDEEEEFFFF = { isa = PBXNativeTarget; name = Sample; buildConfigurationList = 111122223333444455556666; };
                111122223333444455556666 = { buildConfigurations = (123456781234567812345678, 876543218765432187654321); };
                123456781234567812345678 /* Release */ = {
                    isa = XCBuildConfiguration;
                    buildSettings = {
                        DEVELOPMENT_TEAM = DEFAULTAAA;
                        "DEVELOPMENT_TEAM[sdk=iphoneos*]" = OLDTEAMAAA;
                        "DEVELOPMENT_TEAM[sdk=iphonesimulator*]" = SIMTEAMAAA;
                        CODE_SIGN_STYLE = Automatic;
                    };
                    name = Release;
                };
                876543218765432187654321 /* Debug */ = {
                    isa = XCBuildConfiguration;
                    buildSettings = {
                        DEVELOPMENT_TEAM = KEEPDEBUGA;
                    };
                    name = Debug;
                };
            };
        }
        """.utf8)
        let modified = try SigningProjectEditor.changed(original, target: "Sample", configuration: "Release", sdk: "iphoneos", team: "NEWTEAMAAA")
        XCTAssertEqual(String(decoding: modified, as: UTF8.self), String(decoding: original, as: UTF8.self)
            .replacingOccurrences(of: "OLDTEAMAAA", with: "NEWTEAMAAA"))
        XCTAssertThrowsError(try SigningProjectEditor.changed(original, target: "Other", configuration: "Release",
                                                               sdk: "iphoneos", team: "NEWTEAMAAA"))
        let ambiguous = Data(String(decoding: original, as: UTF8.self)
            .replacingOccurrences(of: "sdk=iphoneos*", with: "sdk=iphoneos*][arch=arm64").utf8)
        XCTAssertThrowsError(try SigningProjectEditor.changed(ambiguous, target: "Sample", configuration: "Release",
                                                               sdk: "iphoneos", team: "NEWTEAMAAA"))
    }

    @MainActor
    func testSigningChangeRollsBackWhenResolvedTeamDoesNotMatch() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("project.pbxproj")
        let change = SigningChange(file: file, target: "Sample", configuration: "Debug",
                                   previousTeam: "OLDTEAMAAA", newTeam: "NEWTEAMAAA", before: Data("old".utf8), after: Data("new".utf8))
        try change.before.write(to: file)
        do {
            try await SigningProjectEditor.apply(change) { false }
            XCTFail("Expected validation to reject the edit.")
        } catch {
            XCTAssertEqual(try Data(contentsOf: file), change.before)
            XCTAssertTrue(FileManager.default.fileExists(atPath: change.backup.path))
        }
    }

    @MainActor
    func testSigningBackupMatchesSelectedTargetAndConfigurationAndRejectsLaterEdits() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("Sample.xcodeproj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        let file = project.appendingPathComponent("project.pbxproj")
        let original = Data("original".utf8)
        let first = SigningChange(file: file, target: "Sample", configuration: "Release",
                                  previousTeam: "OLDTEAMAAA", newTeam: "NEWTEAMAAA",
                                  before: original, after: Data("app edit".utf8))
        let second = SigningChange(file: file, target: "Helper", configuration: "Debug",
                                   previousTeam: "OLDTEAMBBB", newTeam: "NEWTEAMBBB",
                                   before: first.after, after: Data("app and helper edits".utf8))
        defer {
            try? FileManager.default.removeItem(at: first.backup)
            try? FileManager.default.removeItem(at: second.backup)
        }
        func target(_ name: String, _ configuration: String) -> ResolvedTarget {
            ResolvedTarget(target: name, settings: ["PROJECT_FILE_PATH": project.path, "CONFIGURATION": configuration])
        }
        try original.write(to: file)
        try await SigningProjectEditor.apply(first) { true }
        let initial = await SigningProjectEditor.latestBackup(for: target("Sample", "Release"))
        let otherTarget = await SigningProjectEditor.latestBackup(for: target("Helper", "Release"))
        let otherConfig = await SigningProjectEditor.latestBackup(for: target("Sample", "Debug"))
        XCTAssertEqual(initial?.id, first.id)
        XCTAssertNil(otherTarget)
        XCTAssertNil(otherConfig)

        try await SigningProjectEditor.apply(second) { true }
        let stale = await SigningProjectEditor.latestBackup(for: target("Sample", "Release"))
        let active = await SigningProjectEditor.latestBackup(for: target("Helper", "Debug"))
        XCTAssertNil(stale)
        XCTAssertEqual(active?.id, second.id)
        XCTAssertThrowsError(try SigningProjectEditor.rollback(first))
        XCTAssertEqual(try Data(contentsOf: file), second.after)

        try SigningProjectEditor.rollback(second)
        let restored = await SigningProjectEditor.latestBackup(for: target("Sample", "Release"))
        XCTAssertEqual(restored?.id, first.id)
        try SigningProjectEditor.rollback(first)
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testIconManifestUsesAppleLuminosityVariantsAndRejectsClear() throws {
        let manifest = Data(#"{"info":{"version":1},"images":[{"idiom":"universal","size":"1024x1024","filename":"Original.png"}]}"#.utf8)
        let dark = try AppIconCatalog.updatedManifest(manifest, appearance: .dark) { _ in "Dark.png" }
        let tinted = try AppIconCatalog.updatedManifest(dark, appearance: .tinted) { _ in "Tinted.png" }
        let text = String(decoding: tinted, as: UTF8.self)
        for expected in ["Original.png", "Dark.png", "Tinted.png", "luminosity", "tinted", #""platform" : "ios""#] {
            XCTAssertTrue(text.contains(expected))
        }
        XCTAssertThrowsError(try AppIconCatalog.updatedManifest(manifest, appearance: .clear) { _ in "Clear.png" })
        let asset = AppIconCatalog.Resource(url: URL(fileURLWithPath: "/Fixture.appiconset"))
        let composer = AppIconCatalog.Resource(url: URL(fileURLWithPath: "/Fixture.icon"))
        XCTAssertFalse(AppIconCatalog.supported(.dark, for: asset, platform: .macOS, xcode: 27))
        XCTAssertFalse(AppIconCatalog.supported(.dark, for: asset, platform: .iOS, xcode: 15))
        XCTAssertTrue(AppIconCatalog.supported(.tinted, for: asset, platform: .iOS, xcode: 27))
        XCTAssertTrue(AppIconCatalog.supported(.clear, for: composer, platform: .macOS, xcode: 27))
    }

    func testIconComposerDiscoveryUsesTheSelectedXcodeBundle() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appendingPathComponent("Fixture Xcode.app/Contents", isDirectory: true)
        let developer = contents.appendingPathComponent("Developer", isDirectory: true)
        let composer = contents.appendingPathComponent("Applications/Icon Composer.app", isDirectory: true)
        let executable = composer.appendingPathComponent("Contents/MacOS/Icon Composer")
        try FileManager.default.createDirectory(at: developer, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = ["CFBundleIdentifier": "com.apple.IconComposer", "CFBundleExecutable": "Icon Composer",
                     "CFBundlePackageType": "APPL"]
        XCTAssertTrue(BuildBrandingService.writePlist(plist, to: composer.appendingPathComponent("Contents/Info.plist")))
        XCTAssertNil(AppIconCatalog.composerApplication(in: developer, xcode: 27))
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        XCTAssertEqual(AppIconCatalog.composerApplication(in: developer, xcode: 27), composer)
        XCTAssertNil(AppIconCatalog.composerApplication(in: developer, xcode: 16))
        XCTAssertNil(AppIconCatalog.composerApplication(in: root.appendingPathComponent("Other Tools"), xcode: 27))
    }

    func testSingleImageIconBackupStillResets() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = root.appendingPathComponent("Contents.json")
        let backup = root.appendingPathComponent("Backup.json")
        let addedImage = root.appendingPathComponent("Buildlume-legacy.png")
        let original = Data("original".utf8)
        let edited = Data("working copy".utf8)
        let pixels = Data("image data".utf8)
        try edited.write(to: manifest)
        try pixels.write(to: addedImage)
        struct OldBackup: Encodable {
            let catalog: URL
            let image: URL
            let original: Data
            let edited: Data
            let imageData: Data
        }
        try JSONEncoder().encode(OldBackup(catalog: manifest, image: addedImage,
                                           original: original, edited: edited, imageData: pixels)).write(to: backup)
        try AppIconCatalog.reset(backup)
        XCTAssertEqual(try Data(contentsOf: manifest), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: addedImage.path))
    }

    func testIconSourceOverridesStayWithTheSelectedTargetAndConfiguration() throws {
        let first = ResolvedTarget(target: "Primary", settings: ["PROJECT_FILE_PATH": "/Fixture.xcodeproj",
            "CONFIGURATION": "Release", "PLATFORM_NAME": "macosx"])
        var second = first
        second.target = "Companion"
        var debug = first
        debug.settings["CONFIGURATION"] = "Debug"
        var iOS = first
        iOS.settings["PLATFORM_NAME"] = "iphoneos"
        var project = Project(name: "Fixture", path: "/Fixture.xcodeproj", isWorkspace: false)
        project.appIconSourceOverride = "LegacyIcon"
        XCTAssertEqual(try XcodeBuildService.iconSourceOverride(for: first, applicationCount: 1, project: project), "LegacyIcon")
        project.setAppIconSource("NewPrimaryIcon", for: first)
        project.setAppIconSource("CompanionIcon", for: second)
        let saved = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        XCTAssertEqual(try XcodeBuildService.iconSourceOverride(for: first, applicationCount: 1, project: saved), "NewPrimaryIcon")
        XCTAssertEqual(try XcodeBuildService.iconSourceOverride(for: second, applicationCount: 1, project: saved), "CompanionIcon")
        XCTAssertEqual(try XcodeBuildService.iconSourceOverride(for: debug, applicationCount: 1, project: saved), "LegacyIcon")
        XCTAssertEqual(try XcodeBuildService.iconSourceOverride(for: iOS, applicationCount: 1, project: saved), "LegacyIcon")
        XCTAssertThrowsError(try XcodeBuildService.iconSourceOverride(for: first, applicationCount: 2, project: saved))
        project.setAppIconSource(nil, for: first)
        XCTAssertNil(project.appIconSource(for: first))
        XCTAssertNil(try XcodeBuildService.iconSourceOverride(for: first, applicationCount: 1, project: project))
        XCTAssertEqual(project.appIconSource(for: second), "CompanionIcon")
    }

    @MainActor
    func testBundleIconResetIsScopedAndPreservesTheLegacyImage() throws {
        var project = Project(name: "Fixture", path: "/Fixture.xcodeproj", isWorkspace: false)
        let first = ResolvedTarget(target: "Primary", settings: ["PROJECT_FILE_PATH": project.path,
            "CONFIGURATION": "Release", "PLATFORM_NAME": "macosx"])
        var second = first
        second.target = "Companion"
        let original = AppPaths.projectIcon(for: project.id)
        let scoped = AppPaths.projectIcon(for: project.id, appearanceKey: first.appearanceKey)
        AppPaths.ensureDirectories()
        defer {
            try? FileManager.default.removeItem(at: original)
            try? FileManager.default.removeItem(at: scoped)
        }
        try Data("original image".utf8).write(to: original)
        try Data("scoped image".utf8).write(to: scoped)
        project.hasCustomIcon = true
        project.setBundleIcon(true, for: first)
        XCTAssertEqual(project.bundleIconURL(for: first), scoped)
        XCTAssertEqual(project.bundleIconURL(for: second), original)
        XCTAssertTrue(BrandingStore().removeIcon(projectId: project.id, appearanceKey: first.appearanceKey))
        project.setBundleIcon(false, for: first)
        let reloaded = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        XCTAssertNil(reloaded.bundleIconURL(for: first))
        XCTAssertEqual(reloaded.bundleIconURL(for: second), original)
        XCTAssertEqual(try Data(contentsOf: original), Data("original image".utf8))
    }

    func testDisplayNamePreferencesAreIndependentAndCanResetAnInheritedDefault() throws {
        let first = ResolvedTarget(target: "Primary", settings: ["PROJECT_FILE_PATH": "/Fixture.xcodeproj",
            "CONFIGURATION": "Release", "PLATFORM_NAME": "macosx"])
        var second = first
        second.target = "Companion"
        var debug = first
        debug.settings["CONFIGURATION"] = "Debug"
        var iOS = first
        iOS.settings["PLATFORM_NAME"] = "iphoneos"
        var project = Project(name: "Fixture", path: "/Fixture.xcodeproj", isWorkspace: false)
        project.displayNameOverride = "Legacy Name"
        let legacy = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        XCTAssertEqual(legacy.appDisplayNameOverride(for: first), "Legacy Name")
        project.setAppDisplayNameOverride("First App", for: first)
        project.setAppDisplayNameOverride("Second App", for: second)
        let saved = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        XCTAssertEqual(saved.appDisplayNameOverride(for: first), "First App")
        XCTAssertEqual(saved.appDisplayNameOverride(for: second), "Second App")
        XCTAssertEqual(saved.appDisplayNameOverride(for: debug), "Legacy Name")
        XCTAssertEqual(saved.appDisplayNameOverride(for: iOS), "Legacy Name")
        project.setAppDisplayNameOverride(nil, for: first)
        let reset = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        XCTAssertNil(reset.appDisplayNameOverride(for: first))
        XCTAssertEqual(reset.appDisplayNameOverride(for: second), "Second App")
        XCTAssertEqual(reset.appDisplayNameOverride(for: nil), "Legacy Name")
    }

    @MainActor
    func testIconEditAndResetPreserveExistingSourceImages() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = root.appendingPathComponent("NotesIcon.appiconset")
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
        let oldImage = catalog.appendingPathComponent("Original.png")
        try Data("original".utf8).write(to: oldImage)
        let contents = catalog.appendingPathComponent("Contents.json")
        let original = Data(#"{"images":[{"filename":"Original.png","idiom":"universal","platform":"ios","size":"1024x1024"}]}"#.utf8)
        try original.write(to: contents)
        let image = root.appendingPathComponent("New.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.bitmapData?.initialize(repeating: 0, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: image)
        let backup = root.appendingPathComponent("Backup.json")
        let resource = AppIconCatalog.Resource(url: catalog)
        try AppIconCatalog.edit(.dark, in: resource, image: image, backup: backup, platform: .iOS)
        let newImage = try XCTUnwrap(AppIconCatalog.preview(.dark, in: resource, platform: .iOS))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newImage.path))
        XCTAssertEqual(try Data(contentsOf: oldImage), Data("original".utf8))
        try AppIconCatalog.reset(backup)
        XCTAssertEqual(try Data(contentsOf: contents), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: newImage.path))
    }

    func testResettingEarlierIconAppearancePreservesLaterEditsAndCatalogMetadata() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = root.appendingPathComponent("Sample.appiconset", isDirectory: true)
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
        let manifest = catalog.appendingPathComponent("Contents.json")
        try Data("""
        {
          "images": [
            {"idiom":"universal","size":"1024x1024","platform":"ios","filename":"Default.png"},
            {"idiom":"universal","size":"1024x1024","platform":"ios","filename":"OriginalDark.png",
             "appearances":[{"appearance":"luminosity","value":"dark"}]}
          ],
          "info": {"author":"xcode","version":1}
        }
        """.utf8).write(to: manifest)
        let input = root.appendingPathComponent("Input.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.bitmapData?.initialize(repeating: 120, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: input)
        let originalDark = catalog.appendingPathComponent("OriginalDark.png")
        try Data(contentsOf: input).write(to: originalDark)
        let resource = AppIconCatalog.Resource(url: catalog)
        let darkBackup = root.appendingPathComponent("Dark.json")
        let tintedBackup = root.appendingPathComponent("Tinted.json")
        try AppIconCatalog.edit(.dark, in: resource, image: input, backup: darkBackup, platform: .iOS)
        try AppIconCatalog.edit(.tinted, in: resource, image: input, backup: tintedBackup, platform: .iOS)
        let initialDarkImage = try XCTUnwrap(AppIconCatalog.preview(.dark, in: resource, platform: .iOS))
        let initialDarkBytes = try Data(contentsOf: initialDarkImage)
        let tintedImage = try XCTUnwrap(AppIconCatalog.preview(.tinted, in: resource, platform: .iOS))
        let tintedBytes = try Data(contentsOf: tintedImage)
        bitmap.bitmapData?.initialize(repeating: 180, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: input)
        try AppIconCatalog.edit(.dark, in: resource, image: input, backup: darkBackup, platform: .iOS)
        let darkImage = try XCTUnwrap(AppIconCatalog.preview(.dark, in: resource, platform: .iOS))
        XCTAssertNotEqual(darkImage, initialDarkImage)
        XCTAssertNotEqual(try Data(contentsOf: darkImage), initialDarkBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: initialDarkImage.path))
        XCTAssertEqual(AppIconCatalog.preview(.tinted, in: resource, platform: .iOS), tintedImage)
        XCTAssertEqual(try Data(contentsOf: tintedImage), tintedBytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalDark.path))

        func readManifest() throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        }
        var outsideEdit = try readManifest()
        outsideEdit["info"] = ["author": "fixture", "version": 1]
        var conflict = outsideEdit
        var rows = try XCTUnwrap(conflict["images"] as? [[String: Any]])
        let ownedRow = try XCTUnwrap(rows.firstIndex { $0["filename"] as? String == darkImage.lastPathComponent })
        rows[ownedRow]["filename"] = "ExternalDark.png"
        conflict["images"] = rows
        let conflictBytes = try JSONSerialization.data(withJSONObject: conflict)
        try conflictBytes.write(to: manifest)
        XCTAssertThrowsError(try AppIconCatalog.reset(darkBackup))
        XCTAssertEqual(try Data(contentsOf: manifest), conflictBytes)

        try JSONSerialization.data(withJSONObject: outsideEdit).write(to: manifest)
        try AppIconCatalog.reset(darkBackup)
        XCTAssertFalse(FileManager.default.fileExists(atPath: darkImage.path))
        XCTAssertEqual(AppIconCatalog.preview(.dark, in: resource, platform: .iOS), originalDark)
        XCTAssertEqual(AppIconCatalog.preview(.tinted, in: resource, platform: .iOS), tintedImage)
        XCTAssertEqual(try Data(contentsOf: tintedImage), tintedBytes)
        XCTAssertNotNil(AppIconCatalog.loadBackup(tintedBackup))
        XCTAssertEqual((try readManifest()["info"] as? [String: Any])?["author"] as? String, "fixture")

        try AppIconCatalog.reset(tintedBackup)
        XCTAssertNil(AppIconCatalog.preview(.tinted, in: resource, platform: .iOS))
        XCTAssertEqual(AppIconCatalog.preview(.dark, in: resource, platform: .iOS), originalDark)
        XCTAssertEqual((try readManifest()["info"] as? [String: Any])?["author"] as? String, "fixture")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tintedImage.path))
    }

    func testInterruptedIconReplacementResetsBeforeOrAfterTheManifestWasPublished() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for publishesManifest in [false, true] {
            let catalog = root.appendingPathComponent(publishesManifest ? "After.appiconset" : "Before.appiconset")
            try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
            let manifest = catalog.appendingPathComponent("Contents.json")
            let backup = catalog.appendingPathComponent("Backup.json")
            let before = Data(#"{"images":[{"idiom":"universal","size":"1024x1024","filename":"Source.png"}]}"#.utf8)
            let edited = Data(#"{"images":[{"idiom":"universal","size":"1024x1024","filename":"First.png"}]}"#.utf8)
            let replacement = Data(#"{"images":[{"idiom":"universal","size":"1024x1024","filename":"Next.png"}]}"#.utf8)
            let first = AppIconCatalog.GeneratedImage(url: catalog.appendingPathComponent("First.png"), data: Data("first".utf8))
            let next = AppIconCatalog.GeneratedImage(url: catalog.appendingPathComponent("Next.png"), data: Data("next".utf8))
            let initial = AppIconCatalog.Change(catalog: manifest, original: before, edited: edited, images: [first])
            let pending = AppIconCatalog.PendingEdit(before: edited, previous: initial,
                next: AppIconCatalog.Change(catalog: manifest, original: before, edited: replacement, images: [next]))
            try first.data.write(to: first.url)
            try next.data.write(to: next.url)
            try (publishesManifest ? replacement : edited).write(to: manifest)
            try JSONEncoder().encode(initial).write(to: backup)
            let journal = AppIconCatalog.pendingEditURL(backup)
            try JSONEncoder().encode(pending).write(to: journal)

            try AppIconCatalog.reset(backup)

            XCTAssertEqual(try Data(contentsOf: manifest), before)
            for url in [first.url, next.url, journal, backup] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            }
        }
    }

    func testReadsCompiledIconNameFromIOSTarget() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let plist = ["CFBundleIcons": ["CFBundlePrimaryIcon": ["CFBundleIconName": "ComposedNotes"]]]
        XCTAssertTrue(BuildBrandingService.writePlist(plist, to: root.appendingPathComponent("Info.plist")))
        XCTAssertEqual(BuildBrandingService.compiledIconName(in: root, isMac: false), "ComposedNotes")
        XCTAssertNil(BuildBrandingService.compiledIconName(in: root, isMac: true))
    }

    func testBrandingOverridesLocalizedNamesAndKeepsOtherStrings() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Custom Notes.app", isDirectory: true)
        let locale = app.appendingPathComponent("Contents/Resources/fr.lproj", isDirectory: true)
        let nested = app.appendingPathComponent("Contents/PlugIns/Helper.appex/Contents/Resources/fr.lproj", isDirectory: true)
        for folder in [locale, nested] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let strings = #""CFBundleDisplayName" = "Ancien nom"; "NSCameraUsageDescription" = "Photographier";"#
        let file = locale.appendingPathComponent("InfoPlist.strings")
        let nestedFile = nested.appendingPathComponent("InfoPlist.strings")
        try XCTUnwrap(strings.data(using: .utf16)).write(to: file)
        try XCTUnwrap(strings.data(using: .utf16)).write(to: nestedFile)
        let executable = app.appendingPathComponent("Contents/MacOS/Fixture")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        _ = try await ShellRunner.collect(command: "/usr/bin/codesign", arguments: ["--remove-signature", executable.path])
        let plist = ["CFBundleDisplayName": "Original", "CFBundleName": "Original", "CFBundleDevelopmentRegion": "fr",
                     "CFBundleExecutable": "Fixture", "CFBundleIdentifier": "org.example.fixture", "CFBundlePackageType": "APPL"]
        XCTAssertTrue(BuildBrandingService.writePlist(plist, to: app.appendingPathComponent("Contents/Info.plist")))

        _ = try await BuildBrandingService.apply(iconURL: nil, displayName: "Custom Notes", to: app, isMac: true)
        let localized = try XCTUnwrap(BuildBrandingService.readPlist(at: file))
        XCTAssertEqual(localized["CFBundleDisplayName"] as? String, "Custom Notes")
        XCTAssertEqual(localized["CFBundleName"] as? String, "Custom Notes")
        XCTAssertEqual(localized["NSCameraUsageDescription"] as? String, "Photographier")
        XCTAssertEqual(BuildBrandingService.readPlist(at: nestedFile)?["CFBundleDisplayName"] as? String, "Ancien nom")
        XCTAssertEqual(Bundle(url: app)?.localizedInfoDictionary?["CFBundleDisplayName"] as? String, "Custom Notes")
        XCTAssertEqual(try BuildBrandingService.macBundleFilename(for: " Custom Notes "), "Custom Notes.app")
        XCTAssertThrowsError(try BuildBrandingService.macBundleFilename(for: "Folder/Name"))
    }

    func testBrandingPreservesAndVerifiesAnAdHocSignedAppWithNestedCode() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Sample.app")
        let helper = app.appendingPathComponent("Contents/Helpers/SampleHelper.app")
        for (bundle, name) in [(app, "Sample"), (helper, "SampleHelper")] {
            let executable = bundle.appendingPathComponent("Contents/MacOS/" + name)
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
            let plist = ["CFBundleIdentifier": "org.example." + name.lowercased(), "CFBundleName": name,
                         "CFBundleExecutable": name, "CFBundlePackageType": "APPL",
                         "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0"]
            _ = BuildBrandingService.writePlist(plist, to: bundle.appendingPathComponent("Contents/Info.plist"))
        }
        let entitlements = root.appendingPathComponent("Entitlements.plist")
        XCTAssertTrue(BuildBrandingService.writePlist(["com.apple.security.app-sandbox": true], to: entitlements))
        let helperEntitlements = root.appendingPathComponent("HelperEntitlements.plist")
        XCTAssertTrue(BuildBrandingService.writePlist(["com.apple.security.app-sandbox": true,
                                                        "com.apple.security.inherit": true], to: helperEntitlements))
        _ = try await ShellRunner.collect(command: "/usr/bin/codesign",
            arguments: ["--force", "--sign", "-", "--entitlements", helperEntitlements.path, helper.path])
        _ = try await ShellRunner.collect(command: "/usr/bin/codesign",
            arguments: ["--force", "--sign", "-", "--options", "runtime", "--entitlements", entitlements.path, app.path])
        let originalSignature = try XCTUnwrap(XcodeBuildService.signingInformation(at: app, strict: true))
        let originalNestedSignature = try XCTUnwrap(XcodeBuildService.signingInformation(at: helper, strict: true))
        XCTAssertEqual(originalSignature.signingIdentifier, "org.example.sample")
        XCTAssertTrue(originalSignature.hardenedRuntime)
        XCTAssertEqual(originalSignature.entitlements?["com.apple.security.app-sandbox"] as? Bool, true)
        XCTAssertEqual(originalNestedSignature.entitlements?["com.apple.security.inherit"] as? Bool, true)
        let nestedExecutable = helper.appendingPathComponent("Contents/MacOS/SampleHelper")
        let originalHelper = try Data(contentsOf: nestedExecutable)
        let log = try await BuildBrandingService.apply(iconURL: nil, displayName: "Changed",
                                                        to: app, isMac: true, marketingVersion: "2.1", buildNumber: "9")
        XCTAssertTrue(log.contains { $0.contains("verified entitlements and nested signatures") })
        let metadata = try XcodeBuildService.readAppInfo(at: app)
        XCTAssertEqual(metadata.version, "2.1")
        XCTAssertEqual(metadata.buildNumber, "9")
        XCTAssertEqual(BuildBrandingService.readPlist(at: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleDisplayName"] as? String, "Changed")
        XCTAssertTrue(try Data(contentsOf: nestedExecutable) == originalHelper)
        let zip = try await MacPackager.export(format: .appZip, appURL: app, appName: "Sample",
                                              version: metadata.version, buildNumber: metadata.buildNumber,
                                              outputFolder: root, keepLatest: false)
        let extracted = root.appendingPathComponent("Extracted", isDirectory: true)
        _ = try await ShellRunner.collect(command: "/usr/bin/ditto", arguments: ["-x", "-k", zip.path, extracted.path])
        let packagedApp = extracted.appendingPathComponent(app.lastPathComponent)
        let packagedHelper = packagedApp.appendingPathComponent("Contents/Helpers/SampleHelper.app")
        XCTAssertEqual(try XcodeBuildService.signingInformation(at: packagedApp, strict: true), originalSignature)
        XCTAssertEqual(try XcodeBuildService.signingInformation(at: packagedHelper, strict: true), originalNestedSignature)
        let packagedNestedExecutable = packagedHelper.appendingPathComponent("Contents/MacOS/SampleHelper")
        XCTAssertTrue(try Data(contentsOf: packagedNestedExecutable) == originalHelper)
        let tampered = packagedHelper.appendingPathComponent("Contents/Info.plist")
        var changed = try XCTUnwrap(BuildBrandingService.readPlist(at: tampered))
        changed["CFBundleDisplayName"] = "Unexpected"
        XCTAssertTrue(BuildBrandingService.writePlist(changed, to: tampered))
        XCTAssertThrowsError(try XcodeBuildService.signingInformation(at: packagedApp, strict: true))
    }

    func testNetworkPublishFallbackVerifiesBytesAndPreservesAnExistingFile() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        let staged = root.appendingPathComponent("staged")
        let contents = Data("staged output".utf8)
        try contents.write(to: staged)
        let checksum = try await DistributionService.sha256(staged)
        XCTAssertThrowsError(try DistributionService.publishMountedCopy(from: "staged", to: "Unverified.zip", in: fd,
                                                                         expectedSHA256: String(repeating: "0", count: 64)) { ENOTSUP })
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Unverified.zip").path))
        try DistributionService.publishMountedCopy(from: "staged", to: "Package.zip", in: fd, expectedSHA256: checksum) { ENOTSUP }
        let output = root.appendingPathComponent("Package.zip")
        XCTAssertEqual(try Data(contentsOf: output), contents)
        try Data("different output".utf8).write(to: staged)
        XCTAssertThrowsError(try DistributionService.publishMountedCopy(from: "staged", to: "Package.zip", in: fd) { ENOTSUP })
        XCTAssertEqual(try Data(contentsOf: output), contents)
    }

    func testNetworkCopyRejectsAPathOnTheLocalVolume() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Package.zip")
        try Data("fixture".utf8).write(to: source)
        let request = UUID()
        do {
            _ = try await DistributionService.copy(source, to: root, requestID: request, destination: .network)
            XCTFail("A network request must not write to the unmounted local path.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no longer mounted"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(request.uuidString).path))
    }

    func testExternalDeliveryRejectsAnInternalFallbackDirectory() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Package.zip")
        try Data("external fixture".utf8).write(to: source)
        let request = UUID()
        do {
            _ = try await DistributionService.copy(source, to: root, requestID: request, destination: .external)
            XCTFail("An external delivery must reject an internal filesystem.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("mounted external drive"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(request.uuidString).path))
    }

    func testMountedCopyRefusesAPathReplacedAfterTheDirectoryWasOpened() throws {
        let root = try temporaryDirectory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let original = root.appendingPathComponent("Destination", isDirectory: true)
        let moved = root.appendingPathComponent("Moved Destination", isDirectory: true)
        try fm.createDirectory(at: original, withIntermediateDirectories: false)
        let descriptor = open(original.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { close(descriptor) }
        try fm.moveItem(at: original, to: moved)
        try fm.createDirectory(at: original, withIntermediateDirectories: false)
        let source = root.appendingPathComponent("Package.zip")
        try Data("fixture".utf8).write(to: source)
        XCTAssertThrowsError(try DistributionService.copyOnMountedVolume(source, to: original,
            requestID: UUID(), root: descriptor)) {
            XCTAssertTrue($0.localizedDescription.contains("changed before copying"))
        }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: original.path).isEmpty)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: moved.path).isEmpty)
    }

    func testUnresponsiveNetworkOpenDoesNotBlockTheNextDelivery() async throws {
        let releaseOpen = DispatchSemaphore(value: 0)
        defer { releaseOpen.signal() }
        let plan = DistributionPlan(destinations: [.network, .local])
        var receipts: [DistributionReceipt] = []
        await DistributionService.deliver(plan, artifact: URL(fileURLWithPath: "/fixture.zip")) { destination, _ in
            if destination == .network {
                _ = try await DistributionService.openNetworkRoot(timeout: .milliseconds(30)) {
                    _ = releaseOpen.wait(timeout: .now() + .seconds(5))
                    throw POSIXError(.EIO)
                }
            }
            return DistributionOutcome(detail: "Delivered")
        } onReceipt: { receipts.append($0) }
        XCTAssertEqual(receipts.map(\.state), ["running", "failed", "running", "succeeded"])
        XCTAssertTrue(receipts.contains { $0.detail.contains("did not respond") })
    }

    func testICloudFolderAllowsDefaultAndRejectsEscapingAlias() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = root.appendingPathComponent("Cloud", isDirectory: true)
        let outside = root.appendingPathComponent("Cloud Outside", isDirectory: true)
        let selected = cloud.appendingPathComponent("Test Deliveries", isDirectory: true)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let defaultFolder = cloud.appendingPathComponent("iOS Builds", isDirectory: true)
        let link = cloud.appendingPathComponent("Alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        var plan = DistributionPlan(destinations: [.iCloud])
        XCTAssertEqual(try plan.iCloudFolder(defaultFolder: defaultFolder).path,
                       defaultFolder.resolvingSymlinksInPath().path)
        plan.folders[.iCloud] = selected.path
        XCTAssertEqual(try plan.iCloudFolder(defaultFolder: defaultFolder).path,
                       selected.resolvingSymlinksInPath().path)
        plan.folders[.iCloud] = link.path
        XCTAssertThrowsError(try plan.iCloudFolder(defaultFolder: defaultFolder))
    }

    @MainActor
    func testICloudCopyPreservesIndependentUploadOutcome() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let artifact = root.appendingPathComponent("Sample.zip")
        try Data("test package".utf8).write(to: artifact)
        let local = await ICloudUpload.inspect(artifact)
        XCTAssertEqual(local.status, .unconfirmed)
        XCTAssertEqual(ICloudUpload.classify(managed: true, uploaded: false, uploading: false,
                                            hasUploadError: false, hasConflict: false), .pending)
        XCTAssertEqual(ICloudUpload.classify(managed: true, uploaded: false, uploading: true,
                                            hasUploadError: false, hasConflict: false), .uploading)
        XCTAssertEqual(ICloudUpload.classify(managed: true, uploaded: true, uploading: false,
                                            hasUploadError: false, hasConflict: false), .uploaded)
        XCTAssertEqual(ICloudUpload.classify(managed: false, uploaded: true, uploading: false,
                                            hasUploadError: false, hasConflict: false), .unconfirmed)
        XCTAssertEqual(ICloudUpload.classify(managed: true, uploaded: false, uploading: false,
                                            hasUploadError: false, hasConflict: false, excluded: true), .excluded)
        let status = ICloudUpload.classify(managed: true, uploaded: false, uploading: false,
                                           hasUploadError: true, hasConflict: false)
        var receipts: [DistributionReceipt] = []
        await DistributionService.deliver(DistributionPlan(destinations: [.iCloud]), artifact: artifact, perform: { _, file in
            DistributionOutcome(detail: "Copied", copiedPath: file.path, iCloudUpload: ICloudUpload(status: status))
        }, onReceipt: { receipts.append($0) })
        XCTAssertEqual(receipts.last?.state, "succeeded")
        XCTAssertEqual(receipts.last?.iCloudUpload?.status, .failed)
        XCTAssertEqual(receipts.last?.copiedPath, artifact.path)
    }

    func testICloudUploadProgressSupersedesAStaleProviderError() {
        let active = ICloudUpload.classify(managed: true, uploaded: false, uploading: true,
                                          hasUploadError: true, hasConflict: false)
        XCTAssertEqual(active, .uploading)
        XCTAssertTrue(active.needsRefresh)
        XCTAssertEqual(ICloudUpload.classify(managed: true, uploaded: true, uploading: true,
                                             hasUploadError: true, hasConflict: false), .uploading)
        XCTAssertEqual(ICloudUpload.classify(managed: true, uploaded: true, uploading: false,
                                             hasUploadError: true, hasConflict: false), .uploaded)
        let failed = ICloudUpload.classify(managed: true, uploaded: false, uploading: false,
                                          hasUploadError: true, hasConflict: false)
        XCTAssertEqual(failed, .failed)
        XCTAssertTrue(failed.needsRefresh)
        XCTAssertEqual(ICloudUpload.classify(managed: true, uploaded: true, uploading: true,
                                             hasUploadError: true, hasConflict: true), .conflict)
    }

    func testICloudMetadataDistinguishesAMissingPackageFromAnUnmanagedCopy() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Local.zip")
        try Data("local fixture".utf8).write(to: file)
        let local = await ICloudUpload.inspect(file)
        XCTAssertEqual(local.status, .unconfirmed)
        XCTAssertNil(local.unavailableAt)
        XCTAssertTrue(local.status.needsRefresh)
        try FileManager.default.removeItem(at: file)
        let missing = await ICloudUpload.inspect(file)
        XCTAssertEqual(missing.status, .missing)
        XCTAssertNil(missing.unavailableAt)
        XCTAssertFalse(missing.status.needsRefresh)
    }

    @MainActor
    func testCloudFailureDoesNotPreventOtherDestinations() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let artifact = root.appendingPathComponent("Sample.zip")
        try Data("test package".utf8).write(to: artifact)
        let local = root.appendingPathComponent("Dest")
        let id = UUID()
        let plan = DistributionPlan(destinations: [.github, .local])
        var receipts: [DistributionReceipt] = []
        await DistributionService.deliver(plan, artifact: artifact, perform: { destination, file in
            if destination == .github { throw BuildError.generic("Upload denied") }
            let url = try await DistributionService.copy(file, to: local, requestID: id)
            return DistributionOutcome(detail: url.path, copiedPath: url.path)
        }, onReceipt: { receipts.append($0) })
        XCTAssertEqual(receipts.map(\.state), ["running", "failed", "running", "succeeded"])
        let result = local.appendingPathComponent(id.uuidString).appendingPathComponent(artifact.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: result), try Data(contentsOf: artifact))
        do {
            _ = try await DistributionService.copy(artifact, to: local, requestID: id)
            XCTFail("A duplicate destination must not overwrite the receipt's artifact.")
        } catch {}
    }

    func testMountedCopyRetryRecoversOnlyAnExactRegularFile() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Sample.zip")
        let bytes = Data("verified package".utf8)
        try bytes.write(to: source)
        let destination = root.appendingPathComponent("Destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let descriptor = open(destination.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { if descriptor >= 0 { close(descriptor) } }
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        let checksum = try await DistributionService.sha256(source)

        let initial = UUID()
        let existing = try DistributionService.copyOnMountedVolume(source, to: destination, requestID: initial,
                                                                    root: descriptor, expectedSHA256: checksum)
        let retry = UUID()
        let recovered = try DistributionService.copyOnMountedVolume(source, to: destination, requestID: retry,
            root: descriptor, expectedSHA256: checksum, recoveryRequestIDs: [initial])
        XCTAssertEqual(recovered, existing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent(retry.uuidString).path))

        let different = Data("different package".utf8)
        try different.write(to: existing, options: .atomic)
        let decoy = UUID()
        let decoyFolder = destination.appendingPathComponent(decoy.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: decoyFolder, withIntermediateDirectories: true)
        let linked = decoyFolder.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: source)
        let fresh = try DistributionService.copyOnMountedVolume(source, to: destination, requestID: retry,
            root: descriptor, expectedSHA256: checksum, recoveryRequestIDs: [decoy, initial])
        XCTAssertEqual(fresh.deletingLastPathComponent().lastPathComponent, retry.uuidString)
        XCTAssertEqual(try Data(contentsOf: fresh), bytes)
        XCTAssertEqual(try Data(contentsOf: existing), different)
        XCTAssertTrue(try linked.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    }

    @MainActor
    func testDistributionDraftsStayWithTheirOwnProjectDuringSelectionChanges() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let firstURL = root.appendingPathComponent("First.xcodeproj", isDirectory: true)
        let secondURL = root.appendingPathComponent("Second.xcworkspace", isDirectory: true)
        for url in [firstURL, secondURL] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let model = AppModel()
        let first = try XCTUnwrap(model.addProject(from: firstURL))
        let second = try XCTUnwrap(model.addProject(from: secondURL))
        model.selectedProjectId = first.id
        var firstDraft = model.distributionDraft(for: try XCTUnwrap(model.selectedProject))
        firstDraft.scheme = "First Scheme"
        firstDraft.targetID = "First Target"
        firstDraft.destination = .macOS
        firstDraft.detectsDefaultDestination = false
        firstDraft.marketingVersion = "3.1"
        firstDraft.notes = "First draft release notes"
        firstDraft.enabled = [.local, .external]
        firstDraft.folders[.local] = root.appendingPathComponent("First Output").path
        model.updateDistributionDraft(firstDraft, projectID: first.id)

        model.selectedProjectId = second.id
        var secondDraft = model.distributionDraft(for: try XCTUnwrap(model.selectedProject))
        XCTAssertEqual(secondDraft.enabled, [.local])
        XCTAssertTrue(secondDraft.folders.isEmpty)
        secondDraft.scheme = "Second Scheme"
        secondDraft.configuration = "QA"
        secondDraft.useExistingRelease = true
        secondDraft.tag = "second-test"
        secondDraft.notes = "Second draft release notes"
        model.updateDistributionDraft(secondDraft, projectID: second.id)

        model.selectedProjectId = first.id
        XCTAssertEqual(model.distributionDraft(for: try XCTUnwrap(model.selectedProject)), firstDraft)
        model.selectedProjectId = second.id
        XCTAssertEqual(model.distributionDraft(for: try XCTUnwrap(model.selectedProject)), secondDraft)
        let reopened = AppModel()
        XCTAssertEqual(reopened.distributionDraft(for: try XCTUnwrap(reopened.projects.project(with: first.id))),
                       DistributionDraft(project: first))
    }

    @MainActor
    func testRegisteringSamePathPreservesExistingProjectAndSelectionsAreIndependent() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("One.xcodeproj")
        let second = root.appendingPathComponent("Two.xcworkspace")
        for url in [first, second] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let model = AppModel()
        let one = try XCTUnwrap(model.addProject(from: first))
        model.projects.update(one.id) { $0.displayNameOverride = "Custom One" }
        let two = try XCTUnwrap(model.addProject(from: second))
        XCTAssertEqual(model.selectedProject?.id, two.id)
        XCTAssertNil(model.selectedProject?.displayNameOverride)
        XCTAssertEqual(model.addProject(from: first)?.id, one.id)
        XCTAssertEqual(model.selectedProject?.displayNameOverride, "Custom One")
        model.selectedProjectId = nil
        XCTAssertNil(model.selectedProject)
        XCTAssertEqual(SidebarSection.distribution.title, "GitHub & Distribution")
    }

    func testGitHubRemoteParserRejectsLookalikeHostsAndCredentialsAreOmitted() {
        XCTAssertNil(GitService.repoFullName(fromRemote: "https://notgithub.com/org/repo"))
        XCTAssertNil(GitService.repoFullName(fromRemote: "https://github.com/org/repo/extra"))
        XCTAssertEqual(GitService.repoFullName(fromRemote: "git@github.com:org/repo.git"), "org/repo")
        XCTAssertEqual(GitService.repoFullName(fromRemote: "https://github.com/org/repo.git"), "org/repo")
    }

    func testLocalGitReviewSeparatesStagedWorkingTreeAndUntrackedChanges() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("Apps/Fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try await GitService.initRepository(at: root)
        let source = nested.appendingPathComponent("Example.txt")
        try Data("staged line\n".utf8).write(to: source)
        try await GitService.stageAll(at: root)
        try Data("working copy line\n".utf8).write(to: source)
        try Data("untracked text\n".utf8).write(to: root.appendingPathComponent("Sibling File.txt"))

        let working = try await GitService.changes(.workingTree, at: nested)
        XCTAssertTrue(working.text.contains("-staged line"))
        XCTAssertTrue(working.text.contains("+working copy line"))
        let staged = try await GitService.changes(.staged, at: nested)
        XCTAssertTrue(staged.text.contains("+staged line"))
        XCTAssertFalse(staged.text.contains("working copy line"))
        let untracked = try await GitService.changes(.untracked, at: nested)
        XCTAssertEqual(untracked.text, "Sibling File.txt")
        let limited = try await GitService.changes(.workingTree, at: nested, byteLimit: 16)
        XCTAssertTrue(limited.truncated)
        XCTAssertLessThanOrEqual(limited.text.utf8.count, 16)
        let afterReview = try await GitService.changes(.staged, at: nested)
        XCTAssertEqual(afterReview.text, staged.text)
        XCTAssertEqual(try Data(contentsOf: source), Data("working copy line\n".utf8))
    }

    func testReleaseCheckoutRequiresTrackedSourceAndCleanRepositoryAcrossMonorepo() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("Apps/Client")
        let tracked = nested.appendingPathComponent("Tracked [App].xcodeproj")
        let ignored = nested.appendingPathComponent("Ignored.xcworkspace")
        for folder in [tracked, ignored] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("fixture project".utf8).write(to: tracked.appendingPathComponent("project.pbxproj"))
        try Data("fixture workspace".utf8).write(to: ignored.appendingPathComponent("contents.xcworkspacedata"))
        try Data("Ignored.xcworkspace/\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        func git(_ arguments: [String]) async throws {
            for try await _ in ShellRunner.stream(command: GitService.gitPath, arguments: arguments, cwd: root) {}
        }
        try await GitService.initRepository(at: root)
        try await git(["config", "user.name", "Buildlume Test"])
        try await git(["config", "user.email", "fixture@example.invalid"])
        try await git(["config", "commit.gpgsign", "false"])
        try await git(["config", "core.hooksPath", "/dev/null"])
        try await GitService.stageAll(at: root)
        try await GitService.commit(message: "Fixture only", at: root)
        try await GitService.setRemote(repoFullName: "example/buildlume-fixture", at: root)

        let project = Project(name: "Tracked", path: tracked.path, isWorkspace: false)
        let checkout = try await GitService.releaseCheckout(for: project)
        XCTAssertEqual(checkout.repository, "example/buildlume-fixture")
        let plan = DistributionPlan(destinations: [.github], repository: checkout.repository,
                                    releaseTag: "test", expectedRevision: checkout.revision)
        try await GitService.verifyReleaseCheckout(for: project, plan: plan)

        let workspace = Project(name: "Ignored", path: ignored.path, isWorkspace: true)
        do {
            _ = try await GitService.releaseCheckout(for: workspace)
            XCTFail("An ignored workspace cannot be associated with a release revision.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Commit the selected Xcode project, workspace, or package manifest"))
        }

        try Data("uncommitted sibling".utf8).write(to: root.appendingPathComponent("Sibling.txt"))
        let dirty = await GitService.status(at: nested)
        XCTAssertFalse(dirty.isClean)
        do {
            try await GitService.verifyReleaseCheckout(for: project, plan: plan)
            XCTFail("A change elsewhere in the same checkout must block release delivery.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("verify that the checkout is clean"))
        }
    }

    private func temporaryDirectory() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        return path
    }
}
