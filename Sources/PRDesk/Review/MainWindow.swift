import SwiftUI

/// The single PRDesk window: reviews on the left, the selected diff in the middle, its files in the inspector.
struct MainWindow: View {
    static let id = "main"

    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    @Environment(\.openURL) private var openURL
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var window: MainWindowState

    init(state: MainWindowState = MainWindowState()) {
        _window = State(initialValue: state)
    }

    var body: some View {
        @Bindable var hub = hub
        NavigationSplitView {
            ReviewList(selection: $hub.selection)
                .navigationSplitViewColumnWidth(min: 230, ideal: 290, max: 420)
        } detail: {
            detail
                .inspector(isPresented: $window.showsInspector) {
                    inspector
                        .inspectorColumnWidth(min: 220, ideal: 290, max: 460)
                }
        }
        .navigationTitle("PRDesk")
        .frame(minWidth: 1000, minHeight: 560)
        .focusedSceneValue(\.mainWindow, window)
        .onAppear {
            window.page.onEvent = hub.handle
            hub.reviewsChanged()
        }
        .onChange(of: store.localTrials) { hub.reviewsChanged() }
        .onChange(of: store.draftsToReview) { hub.reviewsChanged() }
        .onChange(of: store.tipWatcher.tips) { _, tips in
            for (target, tip) in tips { hub.noteTip(tip, for: target) }
        }
        .onChange(of: controlActiveState) { _, state in
            if state == .key { Task { await hub.refresh() } }
        }
        .task {
            while !Task.isCancelled {
                await hub.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .alert("Published", isPresented: publishedBinding, presenting: window.publishedURL) { url in
            Button("Open PR") { openURL(url) }
            Button("Done") {}
        } message: { url in
            Text(url.absoluteString)
        }
    }

    @ViewBuilder private var detail: some View {
        if let model = hub.selectedModel {
            ReviewDetail(model: model, window: window)
        } else {
            ContentUnavailableView(
                "Nothing to review", systemImage: "arrow.triangle.pull",
                description: Text("Branches Claude registers for review and your GitHub drafts show up here."))
        }
    }

    @ViewBuilder private var inspector: some View {
        if let model = hub.selectedModel {
            FileInspector(model: model, page: window.page)
        } else {
            ContentUnavailableView("No files", systemImage: "doc.on.doc")
        }
    }

    private var publishedBinding: Binding<Bool> {
        Binding(get: { window.publishedURL != nil }, set: { if !$0 { window.publishedURL = nil } })
    }
}

/// Every review, grouped by where it lives, with where it stands.
private struct ReviewList: View {
    @Environment(AppStore.self) private var store
    @Binding var selection: ReviewTarget?

    var body: some View {
        List(selection: $selection) {
            if !store.localTrials.isEmpty {
                Section("Local") {
                    ForEach(store.localTrials) { trial in
                        ReviewRow(
                            target: .trial(trial.id), title: trial.title,
                            repo: URL(fileURLWithPath: trial.repoPath).lastPathComponent, branch: trial.branch, date: trial.createdAt)
                    }
                }
            }
            let drafts = store.draftsToReview
            if !drafts.isEmpty {
                Section("GitHub Drafts") {
                    ForEach(drafts) { pr in
                        ReviewRow(
                            target: .pullRequest(repo: pr.repo, number: pr.number), title: pr.title,
                            repo: "\(pr.shortRepo)#\(pr.number)", branch: pr.headRef, date: pr.updatedAt)
                    }
                }
            }
        }
        .overlay {
            if store.localTrials.isEmpty && store.draftsToReview.isEmpty {
                Text("No reviews").foregroundStyle(.secondary)
            }
        }
    }
}

private struct ReviewRow: View {
    @Environment(ReviewHub.self) private var hub
    let target: ReviewTarget
    let title: String
    let repo: String
    let branch: String
    let date: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .lineLimit(2)
            HStack(spacing: 4) {
                Text(repo)
                Text("·")
                Text(branch).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                statusLabel
                let model = hub.model(for: target)
                if let phase = model.deliveryPhase { DeliveryLabel(phase: phase) }
                let pending = model.pendingCount
                if pending > 0 {
                    Label(pending == 1 ? "1 pending" : "\(pending) pending", systemImage: "text.bubble")
                        .foregroundStyle(.orange)
                        .help("Comments and replies not sent to Claude yet")
                }
            }
            .font(.caption)
        }
        .padding(.vertical, 3)
        .tag(target)
    }

    @ViewBuilder private var statusLabel: some View {
        switch hub.status(for: target) {
        case .unreviewed:
            Label("Not reviewed", systemImage: "circle.dashed").foregroundStyle(.secondary)
        case .waiting:
            Label("Waiting on Claude", systemImage: "hourglass").foregroundStyle(.blue)
        case .newCommits:
            Label("New commits", systemImage: "arrow.triangle.branch").foregroundStyle(.green)
        }
    }
}

/// The sidebar's short form of the review's delivery banner.
private struct DeliveryLabel: View {
    let phase: DeliveryPhase

    var body: some View {
        switch phase {
        case .sending:
            Label("Sending…", systemImage: "paperplane").foregroundStyle(.blue)
        case .live:
            Label("Sent", systemImage: "paperplane.fill").foregroundStyle(.blue)
        case .background(let state):
            switch state {
            case nil, .working?: Label("Claude working", systemImage: "gearshape.2").foregroundStyle(.blue)
            case .blocked?: Label("Needs input", systemImage: "exclamationmark.bubble").foregroundStyle(.orange)
            case .idle?: Label("Claude done", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            case .gone?: Label("Session ended", systemImage: "stop.circle").foregroundStyle(.secondary)
            }
        case .replied:
            Label("Claude replied", systemImage: "text.bubble.fill").foregroundStyle(.green)
        case .failed:
            Label("Not delivered", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }
}
