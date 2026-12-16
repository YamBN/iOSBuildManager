import SwiftUI

struct BuildsView: View {
    @EnvironmentObject private var history: BuildHistoryStore
    @EnvironmentObject private var model: AppModel

    @State private var search: String = ""
    @State private var confirmResume = false
    @State private var showAllRequests = false
    @State private var queueActionError: String?

    private var filtered: [BuildRecord] {
        guard !search.isEmpty else { return history.builds }
        let q = search.lowercased()
        return history.builds.filter {
            $0.projectName.lowercased().contains(q) ||
            $0.version.lowercased().contains(q) ||
            $0.outputURL.lastPathComponent.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let error = model.buildQueue.lastError {
                Text(error).foregroundStyle(.red).padding(8)
            }
            if model.buildQueue.state.paused {
                HStack {
                    Label("Queue paused after an interruption", systemImage: "pause.circle")
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Resume Queue…") { confirmResume = true }
                        .disabled(!model.buildQueue.acceptsCommands)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            if let queueActionError {
                Text(queueActionError).foregroundStyle(.red).textSelection(.enabled).padding(8)
            }
            queueSummary
            Divider()
            list
        }
        .navigationTitle("Builds")
        .searchable(text: $search, placement: .toolbar, prompt: "Search builds")
        .confirmationDialog("Resume the interrupted queue?", isPresented: $confirmResume, titleVisibility: .visible) {
            Button("Resume Queue") {
                do {
                    try model.resumeBuildQueue()
                    queueActionError = nil
                } catch { queueActionError = error.localizedDescription }
            }
        } message: {
            Text("Check that the previous build and delivery processes have stopped before resuming.")
        }
        .sheet(isPresented: $showAllRequests) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Build Queue").font(.headline)
                if let queueActionError {
                    Text(queueActionError).foregroundStyle(.red).textSelection(.enabled)
                }
                List(model.buildQueue.state.requestsForInspection) { request in
                    queueRow(request)
                }
                HStack {
                    Spacer()
                    Button("Done") { showAllRequests = false }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
            .frame(minWidth: 580, minHeight: 360)
        }
    }

    @ViewBuilder
    private var queueSummary: some View {
        let requests = model.buildQueue.state.requestsForInspection
        if !requests.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Build Queue").font(.caption.weight(.semibold))
                    Spacer()
                    if requests.count > 5 {
                        Button("All Requests…") { showAllRequests = true }
                    }
                }
                ForEach(requests.prefix(5)) { job in queueRow(job) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private func queueRow(_ job: QueuedBuild) -> some View {
        let original = job.request.targetId ?? job.id
        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(job.project?.name ?? job.request.scheme ?? "Build request")
                if job.request.action == "retry-delivery" {
                    Text("Delivery Retry").foregroundStyle(.secondary)
                }
                if let error = job.error {
                    Text(error).foregroundStyle(.red).lineLimit(2)
                }
            }
            Spacer()
            Text(job.state.capitalized).foregroundStyle(.secondary)
            if model.canOpenDistributionRequest(original) {
                Button("Delivery Details") {
                    showAllRequests = false
                    model.openDistributionRequest(original)
                }
            }
            if let path = job.artifactPath {
                Button("Reveal") { FinderActions.reveal(URL(fileURLWithPath: path)) }
            }
            if ["queued", "running"].contains(job.state) {
                Button("Cancel") {
                    do {
                        try model.cancelBuildRequest(job.id)
                        queueActionError = nil
                    } catch { queueActionError = error.localizedDescription }
                }
                .disabled(!model.buildQueue.acceptsCommands)
                .accessibilityLabel("Cancel " + (job.project?.name ?? job.request.scheme ?? "build request"))
            }
        }
        .font(.caption)
        .buttonStyle(.borderless)
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(history.builds.count) build(s)")
                    .font(.headline)
            }
            Spacer()
            Button(role: .destructive) {
                history.clear()
            } label: {
                Label("Clear History", systemImage: "trash")
            }
            .buttonStyle(.bordered)
            .disabled(history.builds.isEmpty)
        }
        .padding(16)
    }

    private var columnHeader: some View {
        HStack {
            Text("").frame(width: 24)
            Text("Project / Version").frame(maxWidth: .infinity, alignment: .leading)
            Text("Date").frame(width: 150, alignment: .leading)
            Text("Size").frame(width: 80, alignment: .leading)
            Text("Status").frame(width: 90, alignment: .leading)
            Text("").frame(width: 60)
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
        .textCase(.uppercase)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var list: some View {
        if filtered.isEmpty {
            EmptyStateView(
                title: search.isEmpty ? "No Builds Yet" : "No Matches",
                systemImage: "hammer",
                description: Text(search.isEmpty ? "Build a project to populate history." : "Try a different search.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            columnHeader
            Divider()
            List {
                ForEach(filtered) { build in
                    BuildRow(build: build)
                        .contextMenu { contextMenu(for: build) }
                        .swipeActions {
                            Button(role: .destructive) {
                                history.remove(build, deleteFile: false)
                            } label: { Label("Remove", systemImage: "trash") }
                            if build.status == .success {
                                Button {
                                    FinderActions.reveal(build.outputURL)
                                } label: { Label("Reveal", systemImage: "finder") }
                                .tint(.blue)
                            }
                        }
                }
            }
            .listStyle(.inset)
        }
    }

    @ViewBuilder
    private func contextMenu(for build: BuildRecord) -> some View {
        if let request = build.requestID, model.canOpenDistributionRequest(request) {
            Button { model.openDistributionRequest(request) } label: { Label("Delivery Details", systemImage: "shippingbox") }
        }
        if let log = build.log, !log.isEmpty {
            Button { model.inspectedBuildLog = build } label: { Label("View Build Log", systemImage: "scroll") }
        }
        if build.status == .success {
            Button { FinderActions.reveal(build.outputURL) } label: { Label("Reveal in Finder", systemImage: "finder") }
            Button { FinderActions.copyPath(build.outputURL) } label: { Label("Copy Path", systemImage: "doc.on.doc") }
        }
        Divider()
        Button(role: .destructive) {
            history.remove(build, deleteFile: false)
        } label: { Label("Remove from History", systemImage: "trash") }
        if build.status == .success {
            Button(role: .destructive) {
                history.remove(build, deleteFile: true)
            } label: { Label("Remove & Delete Artifact", systemImage: "trash.slash") }
        }
    }
}

private struct BuildRow: View {
    @EnvironmentObject private var model: AppModel
    let build: BuildRecord

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: build.status.systemImage)
                .font(.title3)
                .foregroundStyle(Theme.statusColor(build.status))
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(build.projectName).font(.callout.weight(.semibold))
                    Text("\(build.version) (\(build.buildNumber))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if build.status == .success {
                    Text(build.outputURL.lastPathComponent)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(build.formattedSize).font(.caption.weight(.medium))
                Text(build.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            StatusBadge(status: build.status, compact: true)

            if let log = build.log, !log.isEmpty {
                Button { model.inspectedBuildLog = build } label: {
                    Image(systemName: "scroll")
                }
                .buttonStyle(.borderless)
                .help("View Build Log")
                .accessibilityLabel("View Build Log")
            }
            if build.status == .success {
                Button { FinderActions.reveal(build.outputURL) } label: {
                    Image(systemName: "finder")
                }
                .buttonStyle(.borderless)
                .help("Reveal in Finder")

                Button { FinderActions.copyPath(build.outputURL) } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help("Copy path")
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}
