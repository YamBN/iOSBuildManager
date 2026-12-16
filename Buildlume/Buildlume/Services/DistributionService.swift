import CryptoKit
import Darwin
import Foundation

enum DistributionDestination: String, Codable, CaseIterable, Identifiable, Sendable {
    case local, iCloud, external, network, github, device

    var id: Self { self }
    var title: String {
        switch self {
        case .local: "Local directory"
        case .iCloud: "iCloud Drive"
        case .external: "External drive"
        case .network: "Mounted network volume"
        case .github: "GitHub Release"
        case .device: "Connected Apple device"
        }
    }

    var usesFolder: Bool { self == .local || self == .external || self == .network }

    func validateFolder(_ url: URL) throws {
        let fm = FileManager.default
        var directory: ObjCBool = false
        guard url.path.hasPrefix("/"), fm.fileExists(atPath: url.path, isDirectory: &directory),
              directory.boolValue, fm.isWritableFile(atPath: url.path) else {
            throw BuildError.generic("Choose a writable folder for \(title).")
        }
    }
}

struct DistributionPlan: Codable, Equatable, Sendable {
    var destinations: [DistributionDestination]
    var folders: [DistributionDestination: String] = [:]
    var repository: String?
    var releaseTag: String?
    var releaseTitle: String?
    var releaseNotes: String?
    var useExistingRelease: Bool = false
    var deviceID: String?
    var deviceInstallPolicy: DeviceInstallPolicy?
    var expectedRevision: String?

    func iCloudFolder(defaultFolder: URL = AppPaths.defaultOutputURL) throws -> URL {
        let root = defaultFolder.deletingLastPathComponent()
        try DistributionDestination.local.validateFolder(root)
        let chosen = folders[.iCloud]
        guard chosen?.hasPrefix("/") != false else { throw BuildError.generic("Choose an absolute iCloud Drive folder.") }
        let folder = URL(fileURLWithPath: chosen ?? defaultFolder.path, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        let rootComponents = root.resolvingSymlinksInPath().pathComponents
        guard folder.pathComponents.starts(with: rootComponents) else {
            throw BuildError.generic("Choose a folder inside iCloud Drive.")
        }
        if chosen != nil || FileManager.default.fileExists(atPath: folder.path) {
            try DistributionDestination.local.validateFolder(folder)
        }
        return folder
    }

    /// Checks settings without opening the destination volume. Its availability
    /// is checked at delivery, when each destination can fail independently.
    func validateConfiguration() throws {
        guard !destinations.isEmpty, Set(destinations).count == destinations.count else {
            throw BuildError.generic("Select at least one distinct destination.")
        }
        for destination in destinations where destination.usesFolder {
            guard let path = folders[destination], path.hasPrefix("/"), !path.utf8.contains(0) else {
                throw BuildError.generic("Choose a folder for \(destination.title).")
            }
        }
        if destinations.contains(.iCloud), let path = folders[.iCloud],
           !path.hasPrefix("/") || path.utf8.contains(0) {
            throw BuildError.generic("Choose an absolute iCloud Drive folder.")
        }
        if destinations.contains(.github) {
            guard let repository, GitService.repoFullName(fromRemote: GitService.publicRemote(repoFullName: repository)) == repository,
                  let tag = releaseTag, !tag.isEmpty, tag.utf8.count <= 200,
                  !tag.contains(where: { $0.isWhitespace || $0.isNewline }),
                  let expectedRevision, expectedRevision.count == 40, expectedRevision.allSatisfy(\.isHexDigit) else {
                throw BuildError.generic("Choose a GitHub repository, committed revision and release tag.")
            }
        }
        if destinations.contains(.device), deviceID?.isEmpty != false {
            throw BuildError.generic("Select a connected device.")
        }
    }
}

/// Unsubmitted settings for one project in the distribution workspace.
struct DistributionDraft: Equatable {
    var scheme: String
    var configuration: String
    var workspaceConfiguration = ""
    var destination: BuildDestination
    var detectsDefaultDestination: Bool
    var targetID: String
    var format: ExportFormat?
    var marketingVersion = ""
    var buildNumber = ""
    var tag = ""
    var releaseTitle = ""
    var notes = ""
    var useExistingRelease = false
    var enabled: Set<DistributionDestination> = [.local]
    var folders: [DistributionDestination: String] = [:]
    var deviceID = ""
    var deviceInstallPolicy = DeviceInstallPolicy.firstInstallOnly

    init(project: Project) {
        scheme = project.selectedScheme ?? ""
        configuration = project.configurationName
        destination = project.destination
        detectsDefaultDestination = project.platform == .unknown
        targetID = project.selectedTargetID ?? ""
        format = project.exportFormat
    }
}

struct ICloudUpload: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case unconfirmed, pending, uploading, uploaded, failed, conflict, excluded, missing

        var label: String {
            switch self {
            case .unconfirmed: "Unconfirmed"
            case .pending: "Waiting for upload"
            case .uploading: "Uploading"
            case .uploaded: "Uploaded"
            case .failed: "Upload failed"
            case .conflict: "Sync conflict"
            case .excluded: "Excluded from sync"
            case .missing: "Package unavailable"
            }
        }

        var needsRefresh: Bool {
            switch self {
            case .unconfirmed, .pending, .uploading, .failed: true
            case .uploaded, .conflict, .excluded, .missing: false
            }
        }
    }

    var status: Status
    var checkedAt = Date.now
    var unavailableAt: Date?

    func merging(_ observation: ICloudUpload) -> ICloudUpload {
        let lastCheck = unavailableAt ?? checkedAt
        let check = observation.unavailableAt ?? observation.checkedAt
        guard check >= lastCheck else { return self }
        guard let unavailable = observation.unavailableAt else { return observation }
        var preserved = self
        preserved.unavailableAt = unavailable
        return preserved
    }

    static func classify(managed: Bool?, uploaded: Bool?, uploading: Bool?,
                         hasUploadError: Bool, hasConflict: Bool, excluded: Bool = false) -> Status {
        if hasConflict { return .conflict }
        if excluded { return .excluded }
        // macOS can retain a previous upload error while iCloud retries the file.
        if managed == true, uploading == true { return .uploading }
        if managed == true, uploaded == true { return .uploaded }
        if hasUploadError { return .failed }
        return managed == true && uploaded == false ? .pending : .unconfirmed
    }

    static func inspect(_ file: URL) async -> ICloudUpload {
        let checkedAt = Date.now
        do {
            let status = try await DistributionService.inspectFolder(for: .iCloud) {
                var fresh = file
                fresh.removeAllCachedResourceValues()
                let values = try fresh.resourceValues(forKeys: [
                    .isDirectoryKey, .isSymbolicLinkKey, .isUbiquitousItemKey, .ubiquitousItemIsUploadedKey,
                    .ubiquitousItemIsUploadingKey, .ubiquitousItemUploadingErrorKey,
                    .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemIsExcludedFromSyncKey
                ])
                if values.isDirectory == true || values.isSymbolicLink == true { return Status.missing }
                return classify(managed: values.isUbiquitousItem,
                    uploaded: values.ubiquitousItemIsUploaded, uploading: values.ubiquitousItemIsUploading,
                    hasUploadError: values.ubiquitousItemUploadingError != nil,
                    hasConflict: values.ubiquitousItemHasUnresolvedConflicts == true,
                    excluded: values.ubiquitousItemIsExcludedFromSync == true)
            }
            return ICloudUpload(status: status, checkedAt: checkedAt)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return ICloudUpload(status: .missing, checkedAt: checkedAt)
        } catch let error as POSIXError where error.code == .ENOENT {
            return ICloudUpload(status: .missing, checkedAt: checkedAt)
        } catch {
            return ICloudUpload(status: .unconfirmed, checkedAt: checkedAt, unavailableAt: checkedAt)
        }
    }
}

struct DistributionReceipt: Codable, Equatable, Identifiable, Sendable {
    var id: DistributionDestination { destination }
    var destination: DistributionDestination
    var state: String
    var detail: String
    var copiedPath: String?
    var iCloudUpload: ICloudUpload?
}

struct DistributionOutcome {
    var detail: String
    var copiedPath: String?
    var iCloudUpload: ICloudUpload?
}

enum DistributionService {
    @MainActor
    static func deliver(
        _ plan: DistributionPlan,
        artifact: URL,
        perform: (DistributionDestination, URL) async throws -> DistributionOutcome,
        onReceipt: (DistributionReceipt) -> Void
    ) async {
        for destination in plan.destinations {
            if Task.isCancelled {
                onReceipt(.init(destination: destination, state: "cancelled", detail: "Delivery cancelled."))
                continue
            }
            onReceipt(.init(destination: destination, state: "running", detail: "Delivering…"))
            do {
                try Task.checkCancellation()
                let result = try await perform(destination, artifact)
                onReceipt(.init(destination: destination, state: "succeeded", detail: result.detail,
                                copiedPath: result.copiedPath, iCloudUpload: result.iCloudUpload))
            } catch is CancellationError {
                onReceipt(.init(destination: destination, state: "cancelled", detail: "Delivery cancelled."))
            } catch {
                if Task.isCancelled {
                    onReceipt(.init(destination: destination, state: "cancelled", detail: "Delivery interrupted. Check the destination before retrying."))
                } else {
                    onReceipt(.init(destination: destination, state: "failed", detail: error.localizedDescription))
                }
            }
        }
    }

    static func sha256(_ artifact: URL) async throws -> String {
        let worker = Task.detached(priority: .utility) {
            let reader = try openPackage(artifact)
            defer { try? reader.close() }
            return try checksum(reader)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    private static func openPackage(_ url: URL) throws -> FileHandle {
        try openPackage(named: url.path, in: AT_FDCWD)
    }

    private static func openPackage(named name: String, in directory: Int32) throws -> FileHandle {
        let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let reader = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            throw BuildError.generic("The saved artifact must be a regular file.")
        }
        return reader
    }

    private static func checksum(_ reader: FileHandle) throws -> String {
        var digest = SHA256()
        while let block = try reader.read(upToCount: 1_048_576), !block.isEmpty {
            try Task.checkCancellation()
            digest.update(data: block)
        }
        try Task.checkCancellation()
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func verifyCopy(_ reader: FileHandle, expectedSHA256: String) throws {
        guard try checksum(reader) == expectedSHA256 else {
            throw BuildError.generic("The copy does not match the original package checksum.")
        }
    }

    @MainActor
    static func withArtifactSnapshot<Value>(
        _ artifact: URL,
        perform: @MainActor (URL) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("Buildlume-artifact-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let snapshot = staging.appendingPathComponent(artifact.lastPathComponent)
        try await Task.detached(priority: .utility) {
            let original = artifact.resolvingSymlinksInPath()
            let metadata = try original.resourceValues(forKeys: [.isRegularFileKey])
            guard metadata.isRegularFile == true else {
                throw BuildError.generic("The saved artifact must be a regular file.")
            }
            try FileManager.default.copyItem(at: original, to: snapshot)
            let values = try snapshot.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw BuildError.generic("Could not preserve a regular copy of the saved artifact.")
            }
        }.value
        try Task.checkCancellation()
        return try await perform(snapshot)
    }

    static func copy(_ artifact: URL, to directory: URL, requestID: UUID,
                     destination: DistributionDestination = .local, expectedSHA256: String? = nil,
                     recoveryRequestIDs: [UUID] = []) async throws -> URL {
        let mountedRoot = if destination == .network || destination == .external {
            try await inspectFolder(for: destination) { try openMountedDirectory(directory, destination: destination) }
        } else {
            nil as FileHandle?
        }
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            if let mountedRoot {
                defer { withExtendedLifetime(mountedRoot) {} }
                return try copyOnMountedVolume(artifact, to: directory, requestID: requestID,
                                               root: mountedRoot.fileDescriptor, expectedSHA256: expectedSHA256,
                                               recoveryRequestIDs: recoveryRequestIDs)
            }
            if let expectedSHA256, !recoveryRequestIDs.isEmpty {
                let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                if root >= 0 {
                    defer { close(root) }
                    if let existing = try recoverCopy(named: artifact.lastPathComponent, to: directory,
                                                      root: root, requestIDs: recoveryRequestIDs, expectedSHA256: expectedSHA256) {
                        return existing
                    }
                }
            }
            let fm = FileManager.default
            let requestFolder = directory.appendingPathComponent(requestID.uuidString, isDirectory: true)
            try fm.createDirectory(at: requestFolder, withIntermediateDirectories: true)
            let output = requestFolder.appendingPathComponent(artifact.lastPathComponent)
            let temporary = requestFolder.appendingPathComponent(".copy-" + UUID().uuidString)
            defer { try? fm.removeItem(at: temporary) }
            try Task.checkCancellation()
            let original = try openPackage(artifact)
            try original.close()
            try fm.copyItem(at: artifact, to: temporary)
            let reader = try openPackage(temporary)
            defer { try? reader.close() }
            if let expectedSHA256 {
                try verifyCopy(reader, expectedSHA256: expectedSHA256)
            }
            try Task.checkCancellation()
            guard renamex_np(temporary.path, output.path, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return output
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    static func openNetworkRoot(timeout: DispatchTimeInterval = .seconds(15),
                                openDirectory: @escaping @Sendable () throws -> FileHandle) async throws -> FileHandle {
        try await inspectFolder(for: .network, timeout: timeout, read: openDirectory)
    }

    static func inspectFolder<Value: Sendable>(for destination: DistributionDestination,
                                                timeout: DispatchTimeInterval = .seconds(15),
                                                read: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        // Filesystem calls can remain blocked after task cancellation. Keep
        // the inspection read-only so a late return cannot start a delivery.
        let (results, continuation) = AsyncThrowingStream<Value, any Error>.makeStream()
        DispatchQueue.global(qos: .utility).async {
            do {
                continuation.yield(try read())
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
            continuation.finish(throwing: BuildError.generic(
                "The folder for \(destination.title) did not respond. Check access before retrying."))
        }
        var iterator = results.makeAsyncIterator()
        let result = try await iterator.next()
        try Task.checkCancellation()
        guard let result else { throw CancellationError() }
        return result
    }

    private static func openMountedDirectory(_ directory: URL, destination: DistributionDestination) throws -> FileHandle {
        let root = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard root >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: root, closeOnDealloc: true)
        // Anchor the destination to the open descriptor before checking the
        // volume. A disconnection must not redirect writes beneath the mount.
        var volume = statfs()
        guard fstatfs(root, &volume) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let local = volume.f_flags & UInt32(MNT_LOCAL) != 0
        if destination == .network {
            guard !local else { throw BuildError.generic("The network volume is no longer mounted.") }
        } else {
            let values = try directory.resourceValues(forKeys: [.volumeIsInternalKey, .volumeURLKey])
            guard local, values.volumeIsInternal != true,
                  let mount = values.volume, mount.standardizedFileURL.path != "/" else {
                throw BuildError.generic("Choose a folder on a mounted external drive.")
            }
        }
        guard directoryMatches(root, url: directory) else {
            throw BuildError.generic("The mounted destination changed while opening it. Choose the folder again.")
        }
        return handle
    }

    static func copyOnMountedVolume(_ artifact: URL, to directory: URL, requestID: UUID,
                                   root: Int32, expectedSHA256: String? = nil,
                                   recoveryRequestIDs: [UUID] = []) throws -> URL {
        try Task.checkCancellation()
        guard directoryMatches(root, url: directory) else {
            throw BuildError.generic("The mounted destination changed before copying. Choose the folder again.")
        }
        if let expectedSHA256,
           let existing = try recoverCopy(named: artifact.lastPathComponent, to: directory, root: root,
                                          requestIDs: recoveryRequestIDs, expectedSHA256: expectedSHA256) {
            return existing
        }
        let requestName = requestID.uuidString
        guard mkdirat(root, requestName, 0o700) == 0 || errno == EEXIST else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let request = openat(root, requestName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard request >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(request) }

        let name = artifact.lastPathComponent
        let temporary = ".copy-" + UUID().uuidString
        let source = try openPackage(artifact)
        defer { try? source.close() }
        try writeExclusive(from: source, in: request, name: temporary)
        defer { unlinkat(request, temporary, 0) }
        if let expectedSHA256 { try verifyMountedCopy(temporary, in: request, expectedSHA256: expectedSHA256) }
        try Task.checkCancellation()
        try publishMountedCopy(from: temporary, to: name, in: request, expectedSHA256: expectedSHA256) {
            renameatx_np(request, temporary, request, name, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
        }
        let requestFolder = directory.appendingPathComponent(requestName, isDirectory: true)
        guard directoryMatches(request, url: requestFolder) else {
            throw BuildError.generic("The copy finished but its mounted folder is no longer available at the selected path. Check the original volume before retrying.")
        }
        return requestFolder.appendingPathComponent(name)
    }

    private static func recoverCopy(named name: String, to directory: URL, root: Int32, requestIDs: [UUID],
                                    expectedSHA256: String) throws -> URL? {
        for id in requestIDs {
            try Task.checkCancellation()
            let folder = openat(root, id.uuidString, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard folder >= 0 else { continue }
            defer { close(folder) }
            guard let file = try? openPackage(named: name, in: folder) else { continue }
            defer { try? file.close() }
            let digest = try? checksum(file)
            try Task.checkCancellation()
            guard digest == expectedSHA256 else { continue }

            var verified = stat()
            var named = stat()
            let folderURL = directory.appendingPathComponent(id.uuidString, isDirectory: true)
            guard fstat(file.fileDescriptor, &verified) == 0,
                  fstatat(folder, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  verified.st_dev == named.st_dev, verified.st_ino == named.st_ino,
                  directoryMatches(root, url: directory), directoryMatches(folder, url: folderURL) else { continue }
            return folderURL.appendingPathComponent(name)
        }
        return nil
    }

    private static func directoryMatches(_ descriptor: Int32, url: URL) -> Bool {
        var anchored = stat()
        var current = stat()
        return fstat(descriptor, &anchored) == 0 && stat(url.path, &current) == 0
            && anchored.st_dev == current.st_dev && anchored.st_ino == current.st_ino
    }

    /// Some mounted filesystems lack exclusive rename. Opening the final name
    /// exclusively keeps their existing files intact.
    static func publishMountedCopy(from temporary: String, to name: String, in directory: Int32,
                                   expectedSHA256: String? = nil,
                                   renameExclusive: () -> Int32) throws {
        let result = renameExclusive()
        if result == 0 { return }
        guard result == ENOTSUP || result == EOPNOTSUPP || result == ENOSYS else {
            throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
        }
        let sourceFD = openat(directory, temporary, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard sourceFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let source = FileHandle(fileDescriptor: sourceFD, closeOnDealloc: true)
        defer { try? source.close() }
        try writeExclusive(from: source, in: directory, name: name, expectedSHA256: expectedSHA256)
    }

    private static func verifyMountedCopy(_ name: String, in directory: Int32, expectedSHA256: String) throws {
        let reader = try openPackage(named: name, in: directory)
        defer { try? reader.close() }
        try verifyCopy(reader, expectedSHA256: expectedSHA256)
    }

    private static func writeExclusive(from reader: FileHandle, in directory: Int32, name: String,
                                       expectedSHA256: String? = nil) throws {
        try Task.checkCancellation()
        let access = expectedSHA256 == nil ? O_WRONLY : O_RDWR
        let fd = openat(directory, name, access | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            while let block = try reader.read(upToCount: 1_048_576), !block.isEmpty {
                try Task.checkCancellation()
                try writer.write(contentsOf: block)
            }
            try Task.checkCancellation()
            try writer.synchronize()
            if let expectedSHA256 {
                try writer.seek(toOffset: 0)
                try verifyCopy(writer, expectedSHA256: expectedSHA256)
            }
            try writer.close()
        } catch {
            try? writer.close()
            unlinkat(directory, name, 0)
            throw error
        }
    }

}
