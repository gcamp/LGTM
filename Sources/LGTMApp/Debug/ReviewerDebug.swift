import AppKit
import SwiftUI

/// `reviewers:` prints the reviewers, suggestions and the `gh` commands edits would run; `snapshot:reviewers:` renders
/// the Add Reviewer popover, then a dry-run add. A trial's picks are written to its record, so trials need LGTM_HOME.
@MainActor
enum ReviewerDebug {
    static func run(_ command: String, app: DebugApp) async -> Bool {
        ReviewersModel.dryRun = true
        if let target = DebugCommands.target(in: command, after: "reviewers:") {
            await printReviewers(target)
        } else if let target = DebugCommands.target(in: command, after: "snapshot:reviewers:") {
            do {
                try await snapshot(target, app: app)
            } catch {
                print("error: \(error)")
            }
        } else {
            return false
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
        print("suggestions in \(DebugSnapshot.seconds(since: started))")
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
        let query = DebugEnvironment.reviewerQuery ?? "ju"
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
        print("publish with picks would run: \(Shell.displayLine(ReviewerCommands.add(["alice", "org/team"], number: ref.number, repo: ref.repo)))")
    }

    private static func load(_ model: ReviewModel, context: ReviewContext) async {
        model.reviewers.prepare(context)
        await model.reviewers.loadSuggestions(ref: model.pullRequestRef, files: model.files)
    }

    private static func snapshot(_ target: ReviewTarget, app: DebugApp) async throws {
        if case .trial = target, !DebugEnvironment.usesCopy {
            return print("snapshot:reviewers on a trial needs LGTM_HOME, to keep the real database untouched")
        }
        await app.loadProjectState()
        let model = app.hub.model(for: target)
        await model.load()
        guard let context = model.context else { return print("error: \(model.errorMessage ?? "no context")") }
        if let ref = model.pullRequestRef { await model.conversation.load(ref) }
        await load(model, context: context)
        let reviewers = model.reviewers
        print("suggestions: \(ReviewerSuggestions.merge([reviewers.claude, reviewers.github, reviewers.maintainers], excluding: []).map(\.login))")

        DebugUI.showsReviewerPicker = true
        DebugUI.reviewerQuery = DebugEnvironment.reviewerQuery ?? ""
        defer {
            DebugUI.showsReviewerPicker = false
            DebugUI.reviewerQuery = ""
        }
        app.hub.selection = target
        let state = MainWindowState()
        if model.pullRequestRef != nil, case .pullRequest = target { state.show(.conversation, for: model) }
        let window = DebugSnapshot.window(app.mainWindow(state))
        try await Task.sleep(for: .seconds(4))
        guard let popover = DebugSnapshot.popover() else { return print("no popover window") }
        print("search focused in \(type(of: popover)): \(popover.firstResponder is NSTextView ? "yes" : "no (\(popover.firstResponder.map { "\(type(of: $0))" } ?? "none"))")")
        try await DebugSnapshot.capture(
            [.init(name: "reviewers-window", window: window, webView: state.page.webView), .init(name: "reviewers-popover", window: popover)],
            settle: .milliseconds(1500))
        popover.close()
        window.orderOut(nil)

        // A dry-run add: the inspector shows the pick at once, as GitHub would after `gh pr edit`.
        DebugUI.showsReviewerPicker = false
        let conversation = model.conversation.conversation
        let destination = ReviewerDestination.resolve(context, isDraft: conversation?.isDraft)
        let excluded = reviewers.excluded(reviewers.entries(conversation: conversation, destination: destination), conversation: conversation)
        let picks = ReviewerSuggestions.merge([reviewers.claude, reviewers.github, reviewers.maintainers], excluding: excluded)
        if let pick = picks.first, let destination {
            await reviewers.add(pick, to: destination, conversation: model.conversation)
            print("added \(pick.login) to \(destination)")
        }
        let after = DebugSnapshot.window(app.mainWindow(state))
        try await Task.sleep(for: .seconds(3))
        try await DebugSnapshot.capture(after, name: "reviewers-added", webView: state.page.webView)
    }
}
