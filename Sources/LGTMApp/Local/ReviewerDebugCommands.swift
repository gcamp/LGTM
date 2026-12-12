import AppKit
import Foundation
import SwiftUI
import WebKit

/// PRDESK_DEBUG=reviewers:<target> prints the reviewers and every suggestion source, then the `gh` commands adding,
/// removing and re-requesting would run, without running them. snapshot:reviewers:<target> renders the inspector with the
/// Add Reviewer popover open (PRDESK_DEBUG_QUERY types a search), then after a dry-run add, to /tmp/prdesk-snapshot-reviewers-*.
/// A trial's picks are written to its record, so trial targets need LGTM_HOME pointing at a copy.
@MainActor
enum ReviewerDebugCommands {
    static func run(
        _ command: String, store: AppStore, poller: PRPoller, inbox: InboxPoller, hub: ReviewHub, projects: ProjectStore,
        quickActions: QuickActionRunner
    ) async -> Bool {
        ReviewersModel.dryRun = true
        if command.hasPrefix("reviewers:"), let target = DebugCommands.parseTarget(String(command.dropFirst("reviewers:".count))) {
            await printReviewers(target)
            return true
        }
        let prefix = "snapshot:reviewers:"
        guard command.hasPrefix(prefix), let target = DebugCommands.parseTarget(String(command.dropFirst(prefix.count))) else {
            return false
        }
        do {
            try await snapshot(target, store: store, poller: poller, inbox: inbox, hub: hub, projects: projects, quickActions: quickActions)
        } catch {
            print("error: \(error)")
        }
        return true
    }

    private static func printReviewers(_ target: ReviewTarget) async {
        let model = ReviewModel(target: target)
        await model.load()
        guard let context = model.context else { return print("error: \(model.errorMessage ?? "no context")") }
        if let ref = model.pullRequestRef { await model.conversation.load(ref) }
        let started = Date.now
        await load(model, context: context)
        print("suggestions in \(String(format: "%.1f", Date.now.timeIntervalSince(started)))s")
        let reviewers = model.reviewers
        let conversation = model.conversation.conversation
        let destination = ReviewerDestination.resolve(context, isDraft: conversation?.isDraft)
        let entries = reviewers.entries(conversation: conversation, destination: destination)
        print("destination: \(destination.map(String.init(describing:)) ?? "-"), repo: \(reviewers.repo ?? "-")")
        print("reviewers:")
        for entry in entries { print("  \(entry.actor.login) \(entry.status)") }
        let excluded = reviewers.excluded(entries, conversation: conversation)
        print("excluded: \(excluded.sorted().joined(separator: ", "))")
        for (title, list) in [("claude", reviewers.claude), ("github", reviewers.github), ("maintainers", reviewers.maintainers)] {
            print("\(title):")
            for candidate in list { print("  \(candidate.login)\(candidate.name.map { " (\($0))" } ?? "") — \(candidate.reason ?? "-")") }
        }
        print("popover:")
        let merged = ReviewerSuggestions.merge([reviewers.claude, reviewers.github, reviewers.maintainers], excluding: excluded)
        for candidate in merged { print("  [\(candidate.source)] \(candidate.login) — \(candidate.reason ?? "-")") }
        let query = ProcessInfo.processInfo.environment["PRDESK_DEBUG_QUERY"] ?? "ju"
        if let repo = reviewers.repo {
            let found = await ReviewerDirectory.shared.search(repo: repo, query: query)
            print("search “\(query)”: \(found.map(\.login).joined(separator: ", "))")
            let again = Date.now
            _ = await ReviewerDirectory.shared.search(repo: repo, query: query)
            print("cached search in \(String(format: "%.3f", Date.now.timeIntervalSince(again)))s")
        }
        guard let ref = model.pullRequestRef else { return }
        if let first = merged.first, destination?.holdsReviewers == false {
            await reviewers.add(first, to: .pullRequest(ref), conversation: model.conversation)
        }
        if let requested = entries.first(where: \.canRemove) {
            await reviewers.remove(requested.actor.login, from: .pullRequest(ref), ref: ref, conversation: model.conversation)
        }
        if let reviewed = entries.first(where: \.canRerequest) {
            await reviewers.rerequest(reviewed.actor.login, on: ref, conversation: model.conversation)
        }
        if let error = reviewers.errorMessage { print("error: \(error)") }
        print("publish with picks would run: \(ReviewerCommands.display(ReviewerCommands.add(["alice", "org/team"], number: ref.number, repo: ref.repo)))")
    }

    private static func load(_ model: ReviewModel, context: ReviewContext) async {
        model.reviewers.prepare(context)
        await model.reviewers.loadSuggestions(context: context, ref: model.pullRequestRef, files: model.files)
    }

    private static func snapshot(
        _ target: ReviewTarget, store: AppStore, poller: PRPoller, inbox: InboxPoller, hub: ReviewHub, projects: ProjectStore,
        quickActions: QuickActionRunner
    ) async throws {
        let environment = ProcessInfo.processInfo.environment
        if case .trial = target, environment["LGTM_HOME"] == nil {
            return print("snapshot:reviewers on a trial needs LGTM_HOME, to keep the real database untouched")
        }
        await DebugCommands.loadProjectState(store: store, projects: projects, inbox: inbox)
        let model = hub.model(for: target)
        await model.load()
        guard let context = model.context else { return print("error: \(model.errorMessage ?? "no context")") }
        if let ref = model.pullRequestRef { await model.conversation.load(ref) }
        await load(model, context: context)
        print("suggestions: \(ReviewerSuggestions.merge([model.reviewers.claude, model.reviewers.github, model.reviewers.maintainers], excluding: []).map(\.login))")

        ReviewerDebug.showsPicker = true
        ReviewerDebug.query = environment["PRDESK_DEBUG_QUERY"] ?? ""
        defer {
            ReviewerDebug.showsPicker = false
            ReviewerDebug.query = ""
        }
        hub.selection = target
        let state = MainWindowState()
        if model.pullRequestRef != nil, case .pullRequest = target { state.show(.conversation, for: model) }
        let root = MainWindow(state: state).environment(store).environment(poller).environment(inbox).environment(hub)
            .environment(projects).environment(quickActions)
        let window = DebugCommands.offscreenWindow(root)
        try await Task.sleep(for: .seconds(4))
        guard let popover = NSApp.windows.first(where: { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }) else {
            return print("no popover window")
        }
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            popover.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(1500))
            for (name, shown) in [("reviewers-window", window), ("reviewers-popover", popover)] {
                try await write(shown, webView: name == "reviewers-window" ? state.page.webView : nil, name: "\(name)-\(appearanceName)")
            }
        }
        popover.close()
        window.orderOut(nil)

        // A dry-run add: the inspector shows the pick at once, as GitHub would after `gh pr edit`.
        ReviewerDebug.showsPicker = false
        let entries = model.reviewers.entries(
            conversation: model.conversation.conversation,
            destination: ReviewerDestination.resolve(context, isDraft: model.conversation.conversation?.isDraft))
        let excluded = model.reviewers.excluded(entries, conversation: model.conversation.conversation)
        let picks = ReviewerSuggestions.merge(
            [model.reviewers.claude, model.reviewers.github, model.reviewers.maintainers], excluding: excluded)
        if let pick = picks.first, let destination = ReviewerDestination.resolve(context, isDraft: model.conversation.conversation?.isDraft) {
            await model.reviewers.add(pick, to: destination, conversation: model.conversation)
            print("added \(pick.login) to \(destination)")
        }
        let after = DebugCommands.offscreenWindow(root)
        try await Task.sleep(for: .seconds(3))
        try await DebugCommands.captureBoth(after, state: state, name: "reviewers-added-")
        print("wrote /tmp/prdesk-snapshot-reviewers-{window,popover}-{light,dark}.png")
    }

    private static func write(_ window: NSWindow, webView: WKWebView?, name: String) async throws {
        try await DebugCommands.bitmap(of: window, webView: webView)?.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: "/tmp/prdesk-snapshot-\(name).png"))
    }
}
