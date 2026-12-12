import AppKit
import SwiftUI

enum ReviewSheet: String, Identifiable {
    case send, discard, log, runLog
    var id: String { rawValue }
}

/// Per-window UI state the menu commands drive: sheets, the inspector and the shared diff page.
@MainActor
@Observable
final class MainWindowState {
    let page = DiffPage()
    let inboxBrowser = GitHubBrowser()
    /// GitHub pages opened from a review's links, shown in place of that review until Back to Review.
    let reviewBrowser = GitHubBrowser()
    private(set) var webPageTarget: ReviewTarget?
    var showsInspector = true
    var sheet: ReviewSheet?
    var confirmingPublish = false
    var publishedURL: URL?
    /// Conversation or Changes, per review, as the user last picked it this session.
    var chosenPanes: [ReviewTarget: ReviewPane] = [:]

    /// While a sheet or dialog is up, menu shortcuts must not reach the review behind it.
    var isPresenting: Bool { sheet != nil || confirmingPublish || publishedURL != nil }

    func pane(for model: ReviewModel) -> ReviewPane {
        ReviewPane.resolve(for: model.target, hasConversation: model.pullRequestRef != nil, chosen: chosenPanes[model.target])
    }

    func show(_ pane: ReviewPane, for model: ReviewModel) {
        chosenPanes[model.target] = pane
        if webPageTarget == model.target { webPageTarget = nil }
    }

    func isShowingWebPage(of model: ReviewModel) -> Bool {
        webPageTarget == model.target
    }

    /// GitHub links open in the window over the selected review; others, and ⌘-clicks, in the browser.
    func openLink(_ url: URL, hub: ReviewHub, inBrowser: Bool = false) {
        guard !inBrowser, GitHubBrowser.staysInView(url), let target = hub.selection else {
            NSWorkspace.shared.open(url)
            return
        }
        webPageTarget = target
        reviewBrowser.show(url)
    }

    func closeWebPage() {
        webPageTarget = nil
    }

    /// The page switches to Changes itself when a thread's file is clicked; the rest is the review's.
    func handle(_ event: DiffWebEvent, hub: ReviewHub) {
        if event.type == "view", let pane = event.view.flatMap(ReviewPane.init(rawValue:)), let target = hub.selection {
            chosenPanes[target] = pane
        } else if event.type == "copy", let text = event.text {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } else {
            hub.handle(event)
        }
    }

    /// Reloads what the current view shows: the conversation, or the diff.
    func reload(_ model: ReviewModel) {
        if pane(for: model) == .conversation, let ref = model.pullRequestRef {
            Task { await model.conversation.load(ref) }
        } else {
            Task { await model.load() }
        }
    }

    func toggleSinceLastReview(_ model: ReviewModel) {
        Task { await model.setMode(model.mode == .full ? .sinceLastReview : .full) }
    }

    func editHeader() {
        page.call("editHeader")
    }

    func stepFile(_ delta: Int) {
        page.call("stepFile", delta)
    }

    /// The GitHub page shown over the review, else the PR.
    func openInBrowser(_ model: ReviewModel) {
        let page = isShowingWebPage(of: model) ? reviewBrowser.currentURL : nil
        if let url = page ?? model.context?.pullRequest?.url { NSWorkspace.shared.open(url) }
    }
}
