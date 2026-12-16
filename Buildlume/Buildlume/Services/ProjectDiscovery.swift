import Foundation

struct DiscoveredProject: Hashable, Identifiable, Sendable {
    let url: URL
    let kind: ProjectKind
    var id: String { ProjectDiscovery.pathKey(for: url) }
    var registrationURL: URL { kind == .swiftPackage ? url.deletingLastPathComponent() : url }
    var name: String { kind == .swiftPackage ? url.deletingLastPathComponent().lastPathComponent : url.deletingPathExtension().lastPathComponent }
}

enum ProjectDiscovery {
    enum Event: Sendable {
        case found(DiscoveredProject)
        case progress(visited: Int, denied: Int)
    }

    private static let excluded = Set(["deriveddata", "build", "builds", "archives", "node_modules", "pods", "carthage", "vendor", "sourcepackages",
        "xcuserdata", "xcshareddata", "caches", "packageframeworks", "testresults"])

    static func pathKey(for url: URL) -> String {
        let path = url.standardizedFileURL.path
        // Foundation can return either spelling of these macOS system aliases
        // depending on whether the URL came from a picker or an enumerator.
        for alias in ["/private/tmp", "/private/var", "/private/etc"] where path == alias || path.hasPrefix(alias + "/") {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    static func scan(_ roots: [URL]) -> AsyncStream<Event> {
        AsyncStream { continuation in
            let worker = Task.detached(priority: .utility) {
                walk(roots, cancelled: { Task.isCancelled }, yield: { _ = continuation.yield($0) })
                continuation.finish()
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }

    static func walk(
        _ roots: [URL],
        cancelled: @escaping () -> Bool,
        yield: (Event) -> Void
    ) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]
        var visited = 0
        var denied = 0
        defer { yield(.progress(visited: visited, denied: denied)) }
        var selected = Set<URL>()
        for url in roots where url.isFileURL {
            guard !cancelled() else { return }
            selected.insert(url.standardizedFileURL.resolvingSymlinksInPath())
        }
        let orderedRoots = selected.sorted {
            if $0.pathComponents.count == $1.pathComponents.count { return $0.path < $1.path }
            return $0.pathComponents.count < $1.pathComponents.count
        }
        let selectedPaths = Set(selected.map(pathKey(for:)))
        let mountPaths = Set((fm.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? []).map(pathKey(for:)))
        let systemRoots = ["/System", "/Library", "/usr", "/bin", "/sbin", "/dev", "/etc", "/var/db",
                           pathKey(for: fm.homeDirectoryForCurrentUser.appendingPathComponent("Library"))]
            .map { $0.lowercased() }
        func isSystemLocation(_ key: String) -> Bool {
            let path = key.lowercased()
            return path == "/private" || systemRoots.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        var seen = Set<String>()
        var coveredLocations = Set<String>()
        for root in orderedRoots {
            if cancelled() { return }
            let rootPath = pathKey(for: root)
            guard coveredLocations.insert(rootPath).inserted, !isSystemLocation(rootPath),
                  root.pathComponents.dropFirst().allSatisfy({ !excluded.contains($0.lowercased()) }),
                  !root.pathComponents.dropFirst().contains(where: { $0.hasPrefix(".") }) else { continue }
            guard let values = try? root.resourceValues(forKeys: keys), values.isDirectory == true else {
                denied += 1
                continue
            }
            if let kind = kind(for: root, isDirectory: true) {
                visited += 1
                if seen.insert(rootPath).inserted { yield(.found(.init(url: root, kind: kind))) }
                continue
            }

            let previousDenied = denied
            var visitedSelections = Set<String>()
            // skipPackageDescendants would also hide recognized wrappers on some mounted filesystems.
            guard let entries = fm.enumerator(at: root, includingPropertiesForKeys: nil,
                                               options: [.skipsHiddenFiles], errorHandler: { _, _ in
                denied += 1
                return !cancelled()
            }) else { denied += 1; continue }
            for case let url as URL in entries {
                if cancelled() { return }
                visited += 1
                if visited.isMultiple(of: 128) { yield(.progress(visited: visited, denied: denied)) }
                let path = pathKey(for: url)
                // Check paths before querying attributes on another mounted volume.
                // Its contents are visited when that mount is selected as a root.
                if isSystemLocation(path) || mountPaths.contains(path) {
                    entries.skipDescendants()
                    continue
                }
                guard let values = try? url.resourceValues(forKeys: keys) else { denied += 1; continue }
                if values.isSymbolicLink == true { continue }
                let directory = values.isDirectory == true
                if directory && excluded.contains(url.lastPathComponent.lowercased()) {
                    entries.skipDescendants()
                    continue
                }
                if let kind = kind(for: url, isDirectory: directory) {
                    if seen.insert(path).inserted { yield(.found(.init(url: url, kind: kind))) }
                    if directory { entries.skipDescendants() }
                } else if directory && (values.isPackage == true || ["app", "framework", "bundle", "xcarchive"].contains(url.pathExtension.lowercased())) {
                    entries.skipDescendants()
                    continue
                }
                if directory && selectedPaths.contains(path) { visitedSelections.insert(path) }
            }
            if denied == previousDenied { coveredLocations.formUnion(visitedSelections) }
        }
    }

    private static func kind(for url: URL, isDirectory: Bool) -> ProjectKind? {
        if isDirectory, url.pathExtension.lowercased() == "xcodeproj" { return .xcodeproj }
        if isDirectory, url.pathExtension.lowercased() == "xcworkspace" { return .xcworkspace }
        if !isDirectory, url.lastPathComponent == "Package.swift" { return .swiftPackage }
        return nil
    }
}
