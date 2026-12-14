import AppKit
import SwiftUI

enum ReviewSheet: String, Identifiable {
    case send, approve, discard, log, runLog
    var id: String { rawValue }
}

/// Per-window UI state the menu commands drive: sheets, the inspector and the shared diff page.
@MainActor
@Observable
final class MainWindowState {
    let page = DiffPage()
    let inboxBrowser = GitHubBrowser()
    /// The page an inbox thread's conversation renders in, apart from the review's so neither loses its state.
    let inboxPage = DiffPage()
    let inboxThreads = InboxThreadModel()
    let finder = PageFinder()
    /// The inbox thread open in the window, in either mode.
    private(set) var openedThreadId: InboxItem.ID?
    /// A thread shown as its GitHub page this once, from its summary or a followed link, whatever the preference.
    private(set) var pageOnceThreadId: InboxItem.ID?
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

    /// GitHub links open in the window over the selected review, or over an inbox PR as its thread's page; others, and
    /// ⌘-clicks, in the browser.
    func openLink(_ url: URL, hub: ReviewHub, inBrowser: Bool = false) {
        if hub.selection == nil, openedThreadId != nil { return openInboxLink(url, inBrowser: inBrowser) }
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
        if event.type == "view", let pane = event.view.flatMap(ReviewPane.init(rawValue:)),
           let target = hub.model(key: event.key)?.target {
            chosenPanes[target] = pane
        } else if event.type == "copy", let text = event.text {
            Pasteboard.copy(text)
        } else if event.type == "openFile", let path = event.text,
                  let directory = hub.model(key: event.key)?.context?.workingDirectory {
            Editor.open(URL(fileURLWithPath: directory).appending(path: path).path, line: event.index)
        } else if event.type == "conversation", let request = event.request, let model = hub.model(key: event.key) {
            perform(request, on: model.conversation, page: page)
        } else if event.type == "upload" || event.type == "preview" {
            attach(event, repo: hub.model(key: event.key)?.conversation.subject?.ref.repo, page: page)
        } else {
            hub.handle(event)
        }
    }

    /// The inbox page's events: a thread's conversation is changed in place, its header edited on GitHub directly.
    func handleInbox(_ event: DiffWebEvent, store: AppStore) {
        guard let key = event.key, let model = inboxThreads.model(key: key) else {
            if event.type == "copy", let text = event.text { Pasteboard.copy(text) }
            return
        }
        switch event.type {
        case "copy":
            if let text = event.text { Pasteboard.copy(text) }
        case "conversation":
            if let request = event.request { perform(request, on: model, page: inboxPage) }
        case "upload", "preview":
            attach(event, repo: model.subject?.ref.repo, page: inboxPage)
        case "saveHeader":
            guard let conversation = model.conversation, let title = event.title, let body = event.body else { return }
            let edit: ConversationMutation = conversation.isIssue
                ? .editIssue(id: conversation.id, title: title, body: body)
                : .editPullRequest(id: conversation.id, title: title, body: body)
            Task { _ = await model.perform([edit]) }
        case "merge":
            if case .pullRequest(let ref) = model.subject { store.promptMerge(ref, title: model.conversation?.title ?? "") }
        default:
            break
        }
    }

    /// Runs a page's request, then tells the page whether to clear the form it came from.
    private func perform(_ request: ConversationRequest, on model: ConversationModel, page: DiffPage) {
        Task {
            let ok = await model.perform(request)
            if let token = request.token { page.call("actionDone", ["token": token, "ok": ok] as [String: Any]) }
        }
    }

    /// Uploads a file dropped or pasted in a comment box, or renders a preview, and hands the result back to the page.
    private func attach(_ event: DiffWebEvent, repo: String?, page: DiffPage) {
        guard let id = event.id else { return }
        Task {
            var answer: [String: Any] = ["id": id]
            do {
                guard let repo else { throw Attachments.Failure("No repository to attach to") }
                if event.type == "preview" {
                    answer["html"] = try await Attachments.preview(event.text ?? "", repo: repo)
                } else {
                    guard let name = event.name, let data = event.data.flatMap({ Data(base64Encoded: $0) }) else {
                        throw Attachments.Failure("The file couldn't be read")
                    }
                    answer["markdown"] = try await Attachments.upload(data, name: name, repo: repo)
                }
            } catch {
                answer["error"] = (error as? Attachments.Failure)?.description ?? GitHubClient.describe(error)
            }
            page.call(event.type == "preview" ? "previewDone" : "uploadDone", answer)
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

    func stepComment(_ delta: Int) {
        page.call("stepComment", delta)
    }

    // MARK: - Inbox

    /// The selected thread when it is the one opened; others wait for a click or Return.
    func shownInboxItem(hub: ReviewHub, store: AppStore) -> InboxItem? {
        let ids = hub.selectedInboxIDs
        guard ids.count == 1, ids.first == openedThreadId else { return nil }
        return store.inboxItems(ids).first
    }

    /// The review an inbox PR opens in when shown natively, which the Review menu and the inspector act on.
    func inboxReview(hub: ReviewHub, store: AppStore, preferred: InboxViewMode = .preferred) -> ReviewModel? {
        guard let item = shownInboxItem(hub: hub, store: store), inboxMode(for: item.id, preferred: preferred) == .native,
              let target = InboxSubject(item).reviewTarget
        else { return nil }
        return hub.model(for: target)
    }

    /// The selected review, else the open inbox PR's.
    func shownReview(hub: ReviewHub, store: AppStore, preferred: InboxViewMode = .preferred) -> ReviewModel? {
        hub.selectedModel ?? inboxReview(hub: hub, store: store, preferred: preferred)
    }

    /// Views pass their `@AppStorage` copy of the preference so they follow it.
    func inboxMode(for id: InboxItem.ID, preferred: InboxViewMode = .preferred) -> InboxViewMode {
        InboxViewMode.resolve(preferred: preferred, showsPageOnce: pageOnceThreadId == id)
    }

    /// Opens a thread; its GitHub page only loads once the pane shows it in web mode.
    func openThread(_ id: InboxItem.ID) {
        if pageOnceThreadId != id { pageOnceThreadId = nil }
        openedThreadId = id
    }

    /// The toggle and the menu: the choice sticks for every thread.
    func setInboxMode(_ mode: InboxViewMode) {
        UserDefaults.standard.set(mode.rawValue, forKey: Preferences.inboxViewModeKey)
        pageOnceThreadId = nil
    }

    func showPageOnce(_ id: InboxItem.ID) {
        pageOnceThreadId = id
    }

    /// The thread's page in the browser, unless it already shows it or a page navigated to from it.
    func loadPage(of item: InboxItem, at url: URL) {
        if inboxBrowser.threadId != item.id { inboxBrowser.show(url, threadId: item.id) }
    }

    /// A GitHub link followed in a thread's conversation opens in the pane, as the thread's page would.
    func openInboxLink(_ url: URL, inBrowser: Bool) {
        guard !inBrowser, GitHubBrowser.staysInView(url), let id = openedThreadId else {
            NSWorkspace.shared.open(url)
            return
        }
        inboxBrowser.show(url, threadId: id)
        pageOnceThreadId = id
    }

    /// Where Open in Browser goes for a thread: the page the user navigated to in web mode, else the thread's own.
    func browserURL(for item: InboxItem) -> URL? {
        guard inboxMode(for: item.id) == .web, inboxBrowser.threadId == item.id else { return nil }
        return inboxBrowser.currentURL
    }

    /// The GitHub page shown over the review, else the PR.
    func openInBrowser(_ model: ReviewModel) {
        let page = isShowingWebPage(of: model) ? reviewBrowser.currentURL : nil
        if let url = page ?? model.context?.pullRequest?.url { NSWorkspace.shared.open(url) }
    }
}
