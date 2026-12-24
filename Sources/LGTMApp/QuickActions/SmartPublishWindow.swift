import SwiftUI

/// What the Smart Publish window opens on: the selected trials and drafts, in sidebar order, or a group.
struct SmartPublishRequest: Codable, Hashable, Identifiable {
    var targets: [ReviewTarget] = []
    var group: ReviewGroup.ID?

    var id: String { "smart-publish-" + (group?.uuidString ?? targets.map(\.storageKey).joined(separator: ",")) }
}

/// Takes optional instructions, publishes the items, then starts Claude to link the PRs' descriptions to each other.
/// Stays open until Claude starts, to show what failed.
struct SmartPublishWindow: View {
    static let id = "smart-publish"

    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    @Environment(PRPoller.self) private var poller
    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(\.dismiss) private var dismiss
    let request: SmartPublishRequest
    /// What it was opened on; read once it starts, since published trials leave the store.
    @State private var started: [Row]?
    @State private var instructions = ""
    @State private var isRunning = false
    @State private var problems: [String]?

    private struct Row: Identifiable {
        var id: ReviewTarget
        var title: String
        var isPublished: Bool
    }

    private var group: ReviewGroup? { request.group.flatMap(store.allProjects.reviewGroup) }

    /// A group's reviews as they are now, so an edit made while the window is open counts.
    private var rows: [Row] {
        started ?? (group.map { store.items(of: $0).map(\.target) } ?? request.targets).map { target in
            Row(id: target, title: store.sidebarItem(target)?.title ?? target.storageKey,
                isPublished: store.listedPR(target) != nil && !store.isPublishable(target))
        }
    }

    private func summary(_ rows: [Row]) -> String {
        let link = "Claude edits each PR's description to link the others."
        let unpublished = rows.filter { !$0.isPublished }.count
        if unpublished == 0 { return "All \(rows.count) are published. \(link)" }
        return "Publishes \(unpublished == rows.count ? "these \(rows.count) items" : "\(unpublished) of these \(rows.count)"), then \(link)"
    }

    var body: some View {
        let rows = rows
        VStack(alignment: .leading, spacing: 12) {
            Label(group?.name ?? QuickAction.smartPublish.title, systemImage: group == nil ? QuickAction.smartPublish.symbol : ReviewGroupHeader.symbol)
                .font(.headline)
            Text(summary(rows))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(rows) { row in
                    HStack {
                        Label(row.title, systemImage: "arrow.turn.down.right").lineLimit(1)
                        if row.isPublished {
                            Spacer()
                            Text("Already published").font(.caption).foregroundStyle(.secondary).fixedSize()
                        }
                    }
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
                Button(rows.contains { !$0.isPublished } ? "Publish" : "Link") { start() }
                    .keyboardShortcut(.defaultAction)
                    .commandReturn { start() }
                    .disabled(!canStart)
            }
        }
    }

    private var canStart: Bool {
        let rows = rows
        // Only a group takes PRs that are already published.
        return !isRunning && rows.count > 1 && rows.allSatisfy { store.isPublishable($0.id) || ($0.isPublished && group != nil) }
            && hub.publishing.isDisjoint(with: rows.map(\.id))
    }

    /// Keeps going if the window closes; what failed only shows while it stays open.
    private func start() {
        let (rows, goal) = (rows, group?.name)
        started = rows
        isRunning = true
        Task {
            let problems = await quickActions.smartPublish(rows.map(\.id), goal: goal, instructions: instructions, hub: hub)
            isRunning = false
            Task { await poller.refresh() }
            if problems.isEmpty { dismiss() } else { self.problems = problems }
        }
    }
}
