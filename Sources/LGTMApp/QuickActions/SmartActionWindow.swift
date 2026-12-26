import SwiftUI

/// What Smart Publish or Smart Deploy opens on: the selected reviews, in sidebar order, or a group.
struct SmartActionRequest: Codable, Hashable, Identifiable {
    var action: QuickAction
    var targets: [ReviewTarget] = []
    var group: ReviewGroup.ID?

    var id: String { "\(action.rawValue)-" + (group?.uuidString ?? targets.map(\.storageKey).joined(separator: ",")) }
}

/// Runs a quick action on several reviews at once, with optional instructions for Claude.
struct SmartActionWindow: View {
    static let id = "smart-action"

    let request: SmartActionRequest

    var body: some View {
        if request.action == .smartDeploy {
            SmartDeployForm(request: request)
        } else {
            SmartPublishForm(request: request)
        }
    }
}

extension AppStore {
    /// A group's reviews as they are now, so an edit made while its window is open counts.
    fileprivate func targets(of request: SmartActionRequest) -> [ReviewTarget] {
        group(of: request).map { items(of: $0).map(\.target) } ?? request.targets
    }

    fileprivate func group(of request: SmartActionRequest) -> ReviewGroup? {
        request.group.flatMap(allProjects.reviewGroup)
    }
}

/// Publishes the items, then starts Claude to link the PRs' descriptions to each other.
private struct SmartPublishForm: View {
    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    @Environment(PRPoller.self) private var poller
    @Environment(QuickActionRunner.self) private var quickActions
    let request: SmartActionRequest

    var body: some View {
        let targets = store.targets(of: request)
        let goal = store.group(of: request)?.name
        let published = Set(targets.filter { store.listedPR($0) != nil && !store.isPublishable($0) })
        SmartActionForm(
            action: .smartPublish, goal: goal, summary: summary(of: targets.count, published: published.count),
            rows: targets.map { .init(id: $0, title: store.title(of: $0), note: published.contains($0) ? "Already published" : nil) },
            startTitle: published.count == targets.count ? "Link" : "Publish", runningTitle: "Publishing…",
            // Only a group takes PRs that are already published.
            canStart: targets.count > 1 && targets.allSatisfy { store.isPublishable($0) || (published.contains($0) && goal != nil) }
                && hub.publishing.isDisjoint(with: targets)
        ) { instructions, asIs in
            let result = await quickActions.smartPublish(targets, goal: goal, instructions: instructions, asIs: asIs, hub: hub)
            Task { await poller.refresh() }
            return result
        }
    }

    private func summary(of count: Int, published: Int) -> String {
        let link = "Claude edits each PR's description to link the others."
        if published == count { return "All \(count) are published. \(link)" }
        return "Claude removes internal references, LGTM publishes \(published == 0 ? "these \(count) items" : "\(count - published) of these \(count)"), then \(link)"
    }
}

/// Starts Claude to deploy the PRs that are ready, in the order they need.
private struct SmartDeployForm: View {
    @Environment(AppStore.self) private var store
    @Environment(QuickActionRunner.self) private var quickActions
    let request: SmartActionRequest

    var body: some View {
        let targets = store.targets(of: request)
        let goal = store.group(of: request)?.name
        let ready = Set(quickActions.deployable(targets, in: store).map(\.target))
        SmartActionForm(
            action: .smartDeploy, goal: goal, summary: ShipProgress.deploySummary(ready: ready.count, of: targets.count),
            rows: targets.map { .init(id: $0, title: store.title(of: $0), note: ready.contains($0) ? nil : blocker(of: $0)) },
            startTitle: "Deploy", runningTitle: "Starting Claude…", canStart: ready.count > 1
        ) { instructions, _ in
            SmartActionResult(problems: await quickActions.smartDeploy(targets, goal: goal, instructions: instructions, store: store))
        }
    }

    private func blocker(of target: ReviewTarget) -> String {
        guard let pr = store.listedPR(target) else { return "Not published" }
        return pr.deployBlocker ?? "Claude is working on it"
    }
}

extension AppStore {
    fileprivate func title(of target: ReviewTarget) -> String { sidebarItem(target)?.title ?? target.storageKey }
}

/// The reviews an action takes, a field for optional instructions and its button. Stays open until Claude starts, to
/// show what failed.
private struct SmartActionForm: View {
    struct Row: Identifiable {
        var id: ReviewTarget
        var title: String
        /// Why it is treated apart from the others.
        var note: String?
    }

    @Environment(\.dismiss) private var dismiss
    let action: QuickAction
    let goal: String?
    let summary: String
    let rows: [Row]
    let startTitle: String
    let runningTitle: String
    let canStart: Bool
    /// `asIs` publishes without Claude's cleanup.
    let run: (_ instructions: String, _ asIs: Bool) async -> SmartActionResult
    /// What it was opened on; read once it starts, since the reviews' own state then changes.
    @State private var started: (summary: String, rows: [Row], startTitle: String)?
    @State private var instructions = ""
    @State private var isRunning = false
    @State private var result: SmartActionResult?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(goal ?? action.title, systemImage: goal == nil ? action.symbol : ReviewGroupHeader.symbol)
                .font(.headline)
            Text(started?.summary ?? summary)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(started?.rows ?? rows) { row in
                    HStack {
                        Label(row.title, systemImage: "arrow.turn.down.right").lineLimit(1)
                        if let note = row.note {
                            Spacer()
                            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize()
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
                .disabled(isRunning || result != nil)
            if let result {
                Text(result.problems.joined(separator: "\n\n"))
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            buttons
        }
        .padding(20)
        .frame(width: 480)
        .navigationTitle(action.title)
    }

    @ViewBuilder private var buttons: some View {
        HStack {
            if isRunning { ProgressView(runningTitle).controlSize(.small) }
            Spacer()
            if let result {
                if result.canRunAsIs {
                    Button("Publish As Is") { start(asIs: true) }
                    Button("Try Again") { start() }
                }
                Button("Close") { dismiss() }.keyboardShortcut(.defaultAction)
            } else {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isRunning)
                Button(started?.startTitle ?? startTitle) { start() }
                    .keyboardShortcut(.defaultAction)
                    .commandReturn { start() }
                    .disabled(isRunning || !canStart)
            }
        }
    }

    /// Keeps going if the window closes; what failed only shows while it stays open.
    private func start(asIs: Bool = false) {
        started = started ?? (summary, rows, startTitle)
        result = nil
        isRunning = true
        Task {
            let result = await run(instructions, asIs)
            isRunning = false
            if result.problems.isEmpty { dismiss() } else { self.result = result }
        }
    }
}
