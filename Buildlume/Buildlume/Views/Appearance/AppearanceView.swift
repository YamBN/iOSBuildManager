import AppKit
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

/// Customizes the app **being built**: its icon and its display name. Both are
/// written into the `.app` on the next build, so the app you install carries
/// them — they're not just labels inside this manager.
struct AppearanceView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var projects: ProjectStore
    @EnvironmentObject private var branding: BrandingStore
    @EnvironmentObject private var history: BuildHistoryStore
    let target: ResolvedTarget?
    var openBuildSetup: (() -> Void)? = nil

    /// Preview background only — this changes nothing about the build.
    @State private var previewDark = true
    @State private var isDropTargeted = false

    private var project: Project? { model.selectedProject }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacing) {
                header

                if let project, target != nil || project.isSwiftPackage {
                    nameCard(project).disabled(model.projectIsQueued(project))
                    if let target {
                        ProjectIconCatalogView(project: project, target: target).id(target.id)
                    }
                    iconCard(project).disabled(model.projectIsQueued(project))
                    appliesCard(project)
                } else if project != nil {
                    EmptyStateView(title: "Select an Application Target", systemImage: "app.dashed",
                                   description: Text("Choose the app whose display name and icon you want to edit."))
                        .frame(maxWidth: .infinity, minHeight: 156)
                    if let openBuildSetup {
                        Button("Open Build Setup", action: openBuildSetup)
                            .buttonStyle(.borderedProminent)
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    EmptyStateView(title: "Example App", systemImage: "app.dashed",
                                   description: Text("Select a project to customize its app icon and display name."))
                        .frame(maxWidth: .infinity, minHeight: 156)
                }
            }
            .padding(Theme.spacing)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("App Appearance").font(.title2.weight(.semibold))
            Text(target?.preferredDisplayName ?? project?.name ?? "App icon and display name")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Icon

    private func iconCard(_ project: Project) -> some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    SectionHeader(title: "App Icon", systemImage: "app")
                    Spacer()
                    Picker("", selection: $previewDark) {
                        Label("Dark", systemImage: "moon.fill").tag(true)
                        Label("Light", systemImage: "sun.max.fill").tag(false)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 130)
                    .help("Preview the icon on a dark or light background")
                }

                HStack(alignment: .top, spacing: 18) {
                    iconWell(project)

                    VStack(alignment: .leading, spacing: 10) {
                        previewStrip(project)

                        HStack(spacing: 8) {
                            Button("Choose Image…") { chooseIcon(for: project) }
                                .disabled(target.flatMap { project.appIconSource(for: $0) } != nil)
                            if project.bundleIconURL(for: target) != nil {
                                Button("Reset Icon") {
                                    if branding.removeIcon(projectId: project.id, appearanceKey: target?.appearanceKey) {
                                        projects.update(project.id) { $0.setBundleIcon(false, for: target) }
                                    }
                                }
                            }
                        }

                        Text(target.flatMap { project.appIconSource(for: $0) } == nil
                             ? "Choose or drop a standard icon image. iOS bundle replacement supports legacy icon images."
                             : "This build uses an Xcode icon override. Reset the override before choosing an image.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        if let error = branding.lastError {
                            Text(error).font(.caption).foregroundStyle(.red)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func iconWell(_ project: Project) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(previewDark ? Color.black.opacity(0.55) : Color.white.opacity(0.85))
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? Color.accentColor : Color.primary.opacity(0.15),
                    style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1,
                                       dash: project.bundleIconURL(for: target) == nil ? [5] : [])
                )

            if let icon = currentIcon(project) {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
            } else {
                VStack(spacing: 5) {
                    Image(systemName: "photo.badge.plus")
                        .font(.system(size: 24))
                        .foregroundStyle(.secondary)
                    Text("Drop icon").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 132, height: 132)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers, for: project)
        }
        .onTapGesture { chooseIcon(for: project) }
    }

    /// The icon at the sizes the platform actually shows it at, on the chosen
    /// background — this is where a logo with thin strokes gives itself away.
    private func previewStrip(_ project: Project) -> some View {
        HStack(alignment: .bottom, spacing: 14) {
            ForEach([64, 32, 16], id: \.self) { size in
                VStack(spacing: 4) {
                    Group {
                        if let icon = currentIcon(project) {
                            Image(nsImage: icon)
                                .resizable()
                                .interpolation(.high)
                                .clipShape(RoundedRectangle(cornerRadius: CGFloat(size) * 0.22, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: CGFloat(size) * 0.22, style: .continuous)
                                .fill(Color.primary.opacity(0.12))
                        }
                    }
                    .frame(width: CGFloat(size), height: CGFloat(size))
                    Text("\(size)pt").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(previewDark ? Color.black.opacity(0.55) : Color.white.opacity(0.85))
        )
    }

    private func currentIcon(_ project: Project) -> NSImage? {
        if target.flatMap({ project.appIconSource(for: $0) }) == nil,
           let url = project.bundleIconURL(for: target), let custom = NSImage(contentsOf: url) { return custom }
        let build: BuildRecord?
        if let target {
            build = history.builds.first { $0.projectId == project.id && $0.status == .success && $0.appearanceKey == target.appearanceKey }
        } else {
            build = history.mostRecentSuccess(for: project.id)
        }
        guard let appPath = build?.appPath else { return nil }
        if let url = AppIconExtractor.bestIOSIconURL(appPath: appPath) {
            return NSImage(contentsOf: url)
        }
        return FileManager.default.fileExists(atPath: appPath)
            ? NSWorkspace.shared.icon(forFile: appPath)
            : nil
    }

    // MARK: - Name

    private func nameCard(_ project: Project) -> some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "App Name", systemImage: "textformat")
                TextField(target?.preferredDisplayName ?? project.name, text: Binding(
                    get: { project.appDisplayNameOverride(for: target) ?? "" },
                    set: { newValue in
                        projects.update(project.id) {
                            $0.setAppDisplayNameOverride(newValue.isEmpty ? nil : newValue, for: target)
                        }
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 300)
                if project.appDisplayNameOverride(for: target) != nil {
                    Button("Reset Display Name") {
                        projects.update(project.id) { $0.setAppDisplayNameOverride(nil, for: target) }
                    }
                }
                if let previous = project.displayNameOverride, !previous.isEmpty, target != nil {
                    HStack {
                        LabeledContent("Project Default", value: previous)
                        Button("Clear Default") { projects.update(project.id) { $0.displayNameOverride = nil } }
                    }
                }

                Text(target.map { "Applies to \($0.target) in \($0.configuration) on \($0.platform.rawValue)." }
                     ?? "Applies to the packaged Swift app.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Explanation

    private func appliesCard(_ project: Project) -> some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: 8) {
                Label("Applied on the next build", systemImage: "info.circle")
                    .font(.subheadline.weight(.medium))
                Text("Buildlume customizes a copy of the built app. A signed product must pass signature verification before packaging.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

            }
        }
    }

    // MARK: - Picking

    private func chooseIcon(for project: Project) {
        guard target.flatMap({ project.appIconSource(for: $0) }) == nil else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.image]
        panel.message = "Choose an icon for \(project.name)"
        panel.prompt = "Use"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        applyIcon(url, to: project)
    }

    private func handleDrop(_ providers: [NSItemProvider], for project: Project) -> Bool {
        guard target.flatMap({ project.appIconSource(for: $0) }) == nil,
              let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            guard let url, url.isFileURL else { return }
            Task { @MainActor in
                applyIcon(url, to: project)
            }
        }
        return true
    }

    private func applyIcon(_ url: URL, to project: Project) {
        guard let current = projects.project(with: project.id), !model.projectIsQueued(current),
              target.flatMap({ current.appIconSource(for: $0) }) == nil else { return }
        if branding.importIcon(from: url, projectId: project.id, appearanceKey: target?.appearanceKey) {
            projects.update(project.id) { $0.setBundleIcon(true, for: target) }
        }
    }
}

private struct ProjectIconCatalogView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var projects: ProjectStore
    let project: Project
    let target: ResolvedTarget
    @State private var resources: [AppIconCatalog.Resource] = []
    @State private var verifiedMembership = false
    @State private var resourceURL: URL?
    @State private var appearance: IconAppearance = .standard
    @State private var toolchain = AppIconCatalog.Toolchain()
    @State private var resourceRefresh = 0
    @State private var loading = false
    @State private var error: String?
    @State private var pendingImage: URL?
    @State private var revision = 0

    private struct LoadKey: Equatable {
        let target: ResolvedTarget
        let refresh: Int
    }

    private var resource: AppIconCatalog.Resource? { resources.first { $0.url == resourceURL } }
    private var supportsComposer: Bool {
        AppIconCatalog.supportsComposerBuilds(platform: target.platform, xcode: toolchain.majorVersion)
    }
    private var compatible: Bool {
        guard let resource else { return false }
        return AppIconCatalog.supported(appearance, for: resource, platform: target.platform, xcode: toolchain.majorVersion)
    }

    var body: some View {
        GlassPanel {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: "Xcode App Icon Resources", systemImage: "square.stack.3d.up")
                LabeledContent("Application Target", value: target.target)
                LabeledContent("Resolved Name", value: target.preferredDisplayName)
                if let localized = target.localizedName, localized.value != target.displayName {
                    LabeledContent("Base Display Name", value: target.displayName)
                }
                LabeledContent("Bundle Identifier", value: target.bundleIdentifier)
                LabeledContent("Platform", value: target.platform.rawValue)
                LabeledContent("Configured Icon", value: target.iconName.isEmpty ? "Unspecified" : target.iconName)
                if loading {
                    ProgressView("Reading icon resources…").controlSize(.small)
                } else {
                    HStack {
                        if toolchain.majorVersion > 0 {
                            Text("Xcode \(toolchain.majorVersion)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Refresh Resources") { resourceRefresh += 1 }
                    }
                    Picker("Resource", selection: $resourceURL) {
                        Text("Select…").tag(nil as URL?)
                        ForEach(resources) { Text(resourceLabel($0)).tag(Optional($0.url)) }
                    }
                    if !verifiedMembership, !resources.isEmpty {
                        Text("Showing resources in the project folder. Confirm target membership in Xcode before editing or selecting an override.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let resource { resourceControls(resource) }
                    if supportsComposer, toolchain.iconComposer != nil, resource?.composer != true {
                        HStack {
                            Button("Open Icon Composer") { Task { await openComposer() } }
                            Text("Save a layered icon and add it to the application target in Xcode.")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let saved = project.appIconSource(for: target) {
                        HStack {
                            Text("Build override · " + saved)
                            Button("Reset Build Override") {
                                projects.update(project.id) { $0.setAppIconSource(nil, for: target) }
                            }
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
        }
        .disabled(model.runningQueueRequest || model.projectIsQueued(project))
        .task(id: LoadKey(target: target, refresh: resourceRefresh)) { await load() }
        .confirmationDialog("Change this project’s icon asset?", isPresented: Binding(
            get: { pendingImage != nil }, set: { if !$0 { pendingImage = nil } }
        ), titleVisibility: .visible, presenting: pendingImage) { image in
            Button("Update Asset") { save(image) }
        } message: { _ in
            Text("Buildlume updates the catalog images for this appearance and saves a reversible backup. Xcode compiles the icon on the next build.")
        }
    }

    @ViewBuilder
    private func resourceControls(_ resource: AppIconCatalog.Resource) -> some View {
        if !resource.composer {
            Picker("Appearance", selection: $appearance) {
                ForEach(IconAppearance.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
        }
        HStack {
            if resource.composer {
                if !supportsComposer {
                    Text("Layered icons require a compatible Xcode and application platform.").foregroundStyle(.secondary)
                } else if toolchain.iconComposer == nil {
                    Text("Icon Composer is unavailable in the selected Xcode.").foregroundStyle(.secondary)
                } else {
                    Button("Open in Icon Composer") { Task { await openComposer(resource.url) } }
                    Text("Preview Default, Dark, and the clear and tinted variants in Icon Composer.").foregroundStyle(.secondary)
                }
            } else if compatible {
                if let url = AppIconCatalog.preview(appearance, in: resource, platform: target.platform), let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 64, height: 64).id(revision)
                }
                Button("Choose 1024 × 1024 Image…") { chooseImage() }
                    .dropDestination(for: URL.self) { urls, _ in
                        guard let url = urls.first, url.isFileURL else { return false }
                        pendingImage = url
                        return true
                    }
                if AppIconCatalog.hasEdit(backup(for: resource)) {
                    Button("Reset Variant") {
                        guard !model.runningQueueRequest, !model.projectIsQueued(project) else { return }
                        do {
                            try AppIconCatalog.reset(backup(for: resource))
                            revision += 1
                            error = nil
                        } catch { self.error = error.localizedDescription }
                    }
                }
            } else {
                Text(appearance == .clear
                     ? "Clear uses a layered .icon file and a supported OS. Choose an Icon Composer resource."
                     : "This appearance is unavailable for the selected catalog, platform, or Xcode version.")
                    .foregroundStyle(.secondary)
            }
        }
        if target.iconName != resource.name {
            Button("Use This Resource in Builds") {
                guard resources.filter({ $0.name == resource.name }).count == 1 else {
                    error = "More than one icon resource uses that name. Give the intended asset a unique name in Xcode."
                    return
                }
                projects.update(project.id) { $0.setAppIconSource(resource.name, for: target) }
                error = nil
            }
            .disabled(!AppIconCatalog.supported(.standard, for: resource, platform: target.platform, xcode: toolchain.majorVersion))
            .help("The resource must already belong to the application target in Xcode.")
        }
    }

    private func resourceLabel(_ resource: AppIconCatalog.Resource) -> String {
        guard resources.filter({ $0.name == resource.name }).count > 1 else { return resource.url.lastPathComponent }
        let path = resource.url.path
        let root = target.settings["SRCROOT"].map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL.path + "/" }
        if let root, path.hasPrefix(root) { return String(path.dropFirst(root.count)) }
        return path
    }

    private func backup(for resource: AppIconCatalog.Resource) -> URL {
        let digest = SHA256.hash(data: Data(resource.url.path.utf8)).map { String(format: "%02x", $0) }.joined()
        return AppPaths.supportURL.appendingPathComponent("Icon Backups")
            .appendingPathComponent(digest + "-" + appearance.rawValue + ".json")
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK { pendingImage = panel.url }
    }

    private func openComposer(_ document: URL? = nil) async {
        guard supportsComposer, let app = toolchain.iconComposer, !model.projectIsQueued(project) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        do {
            if let document {
                _ = try await NSWorkspace.shared.open([document], withApplicationAt: app, configuration: configuration)
            } else {
                _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
            }
            error = nil
        } catch {
            self.error = "Could not open Icon Composer in the selected Xcode."
        }
    }

    private func save(_ image: URL) {
        guard let resource, compatible, !model.runningQueueRequest, !model.projectIsQueued(project) else { return }
        do {
            try AppIconCatalog.edit(appearance, in: resource, image: image, backup: backup(for: resource), platform: target.platform)
            if appearance == .standard, (project.appIconSource(for: target) ?? target.iconName) == resource.name {
                projects.update(project.id) { $0.setBundleIcon(false, for: target) }
            }
            revision += 1
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func load() async {
        loading = true
        defer { if !Task.isCancelled { loading = false } }
        error = nil
        do {
            async let detected = AppIconCatalog.activeToolchain()
            async let found = AppIconCatalog.resources(for: target)
            let (active, result) = try await (detected, found)
            guard !Task.isCancelled else { return }
            toolchain = active
            verifiedMembership = result.verifiedMembership
            resources = result.resources
            if let resourceURL, resources.contains(where: { $0.url == resourceURL }) { return }
            let selectedName = project.appIconSource(for: target) ?? target.iconName
            let configured = resources.filter { $0.name == selectedName }
            resourceURL = configured.count == 1 ? configured.first?.url : nil
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}
