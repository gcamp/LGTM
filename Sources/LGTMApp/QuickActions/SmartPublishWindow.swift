import SwiftUI

/// What the Smart Publish window opens on: the selected trials and drafts, in sidebar order.
struct SmartPublishRequest: Codable, Hashable, Identifiable {
    var targets: [ReviewTarget]
    var group: ReviewGroup? = nil

    var id: String { "smart-publish-" + targets.map(\.storageKey).joined(separator: ",") }
}

/// Takes optional instructions, publishes the items, then starts Claude to link the PRs' descriptions to each other.
/// Stays open until Claude starts, to show what failed.
struct SmartPublishWindow: View {
    static let id = "smart-publish"

    @Environment(ProjectStore.self) private var projects
    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    @Environment(PRPoller.self) private var poller
    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(\.dismiss) private var dismiss
    let request: SmartPublishRequest
    /// Read once, since published trials leave the store.
    @State private var titles: [String] = []
    @State private var instructions = ""
    @State private var isRunning = false
    @State private var problems: [String]?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(QuickAction.smartPublish.title, systemImage: QuickAction.smartPublish.symbol).font(.headline)
            if let group = request.group {
                Text(group.name).font(.title3)
                if !projects.reviewGroups.contains(group) && !isRunning && problems == nil {
                    Text("The group changed. Reopen Smart Publish to review its members.").foregroundStyle(.red)
                }
            }
            Text("Publishes these \(request.targets.count) items, then Claude edits each PR's description to link the others.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(titles.enumerated()), id: \.offset) { _, title in
                    Label(title, systemImage: "arrow.turn.down.right").lineLimit(1)
                }
            }
            .font(.callout)
            Text("Instructions for Claude (optional)")
            TextEditor(text: $instructions)
                .font(.body)
                .frame(height: 90)
                .border(.separator)
                .disabled(isRunning || problems != nil)
            if let problems {
                Text(problems.joined(separator: "\n\n"))
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            buttons
        }
        .padding(20)
        .frame(width: 480)
        .navigationTitle(QuickAction.smartPublish.title)
        .onAppear {
            if titles.isEmpty { titles = request.targets.map { store.sidebarItem($0)?.title ?? $0.storageKey } }
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack {
            if isRunning { ProgressView("Publishing…").controlSize(.small) }
            Spacer()
            if problems != nil {
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isRunning)
                Button("Publish") { start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canStart)
            }
        }
    }

    private var canStart: Bool {
        (request.group.map { projects.reviewGroups.contains($0) } ?? true) && !isRunning && request.targets.count > 1 && request.targets.allSatisfy(store.isPublishable)
            && hub.publishing.isDisjoint(with: request.targets)
    }

    /// Keeps going if the window closes; what failed only shows while it stays open.
    private func start() {
        isRunning = true
        Task {
            let problems = await quickActions.smartPublish(request.targets, instructions: instructions, hub: hub, group: request.group)
            isRunning = false
            Task { await poller.refresh() }
            if problems.isEmpty { dismiss() } else { self.problems = problems }
        }
    }
}
