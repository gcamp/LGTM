import AppKit
import SwiftUI

/// What a publish left to say: why something stayed unpublished, or what to look at in what went out.
struct PublishNotice {
    var title: String
    var message: String
    /// What can still go out without Claude's cleanup.
    var uncleaned: [ReviewTarget] = []

    init?(_ outcome: ReviewHub.PublishOutcome) {
        guard !outcome.problems.isEmpty else { return nil }
        let stopped = outcome.published.isEmpty
        title = stopped ? (outcome.uncleaned.isEmpty ? "Not Published" : "Claude Couldn't Clean It Up") : "Published"
        message = ((stopped && !outcome.uncleaned.isEmpty ? ["Nothing was published."] : []) + outcome.problems).joined(separator: "\n\n")
        uncleaned = outcome.uncleaned
    }
}

enum ReviewSheet: String, Identifiable {
    case send, approve, discard, log, runLog
    var id: String { rawValue }
}

/// Per-window UI state the menu commands drive: sheets, the inspector and the shared diff page.
@MainActor
@Observable
final class MainWindowState {
    let page = DiffPage()
    /// The page an inbox thread's conversation renders in, apart from the review's so neither loses its state.
    let inboxPage = DiffPage()
    let finder = PageFinder()
    /// GitHub pages opened from a review's links, shown in place of that review until Back to Review.
    let reviewBrowser = GitHubBrowser()
    private(set) var webPageTarget: ReviewTarget?
    /// T3's page for the selected review's thread, one for the window so switching reviews keeps it loaded.
    let threadPage = T3ThreadPage()
    var showsInspector = true
    var showsThread = UserDefaults.standard.bool(forKey: Preferences.showsThreadKey) {
        didSet { UserDefaults.standard.set(showsThread, forKey: Preferences.showsThreadKey) }
    }
    /// A quick action's thread picked from its banner, shown in place of the review's own.
    private(set) var pickedThread: PickedThread?

    struct PickedThread: Equatable {
        var target: ReviewTarget
        var threadId: String
    }
    var sheet: ReviewSheet?
    /// Set by the Publish menu command; the review publishes at once, with no confirmation.
    var publishRequested = false
    var publishNotice: PublishNotice?
    /// Conversation or Changes, per review, as the user last picked it this session.
    var chosenPanes: [ReviewTarget: ReviewPane] = [:]

    /// While a sheet or dialog is up, menu shortcuts must not reach the review behind it.
    var isPresenting: Bool { sheet != nil || publishNotice != nil }

    func pane(for model: ReviewModel) -> ReviewPane {
        ReviewPane.resolve(for: model.target, hasConversation: model.pullRequestRef != nil, chosen: chosenPanes[model.target])
    }

    /// Publishes the reviews one after another; what failed or only partly worked shows once all are done.
    func publish(_ targets: [ReviewTarget], asIs: Bool = false, hub: ReviewHub, poller: PRPoller) {
        Task {
            let outcome = await hub.publish(targets, asIs: asIs)
            if let notice = PublishNotice(outcome) { publishNotice = notice }
            await poller.refresh()
        }
    }

    func show(_ pane: ReviewPane, for model: ReviewModel) {
        chosenPanes[model.target] = pane
        if webPageTarget == model.target { webPageTarget = nil }
    }

    /// Opens the panel on `threadId`, or on the thread the review's messages go to.
    func showThread(_ threadId: String? = nil, of target: ReviewTarget) {
        pickedThread = threadId.map { PickedThread(target: target, threadId: $0) }
        showsThread = true
    }

    /// Room for the review beside its sidebar and whichever panels are open.
    func minWidth(hasThreadPanel: Bool) -> CGFloat {
        guard showsThread, hasThreadPanel else { return 1000 }
        return 290 + ThreadColumn.reviewMinWidth + ThreadColumn.widths.lowerBound + (showsInspector ? 290 : 0)
    }

    func toggleThread() {
        pickedThread = nil
        showsThread.toggle()
    }

    func pickedThreadId(of target: ReviewTarget) -> String? {
        pickedThread?.target == target ? pickedThread?.threadId : nil
    }

    func isShowingWebPage(of model: ReviewModel) -> Bool {
        webPageTarget == model.target
    }

    /// GitHub links open in the window over the selected review; an inbox PR's, others, and ⌘-clicks, in the browser.
    func openLink(_ url: URL, hub: ReviewHub, inBrowser: Bool = false) {
        guard !inBrowser, GitHubBrowser.staysInView(url), let target = hub.selection else {
            NSWorkspace.shared.open(url)
            return
        }
        webPageTarget = target
        reviewBrowser.show(url)
    }

    /// A PR picked from a stack's menu: its own review when the sidebar lists it, else its GitHub page.
    func openPullRequest(_ url: URL, hub: ReviewHub) {
        if let ref = PullRequestRef.parse(url.absoluteString), hub.selectListed(ref) { return }
        openLink(url, hub: hub)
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
        } else if event.type == "openPullRequest", let url = event.text.flatMap(URL.init(string:)) {
            openPullRequest(url, hub: hub)
        } else if event.type == "openReview", let key = event.text {
            hub.selectListed(key: key)
        } else if event.type == "openFile", let path = event.text,
                  let directory = hub.model(key: event.key)?.context?.workingDirectory {
            Editor.open(URL(fileURLWithPath: directory).appending(path: path).path, line: event.index)
        } else if event.type == "source", let model = hub.model(key: event.key) {
            loadSource(event, of: model)
        } else if event.type == "conversation", let request = event.request, let model = hub.model(key: event.key) {
            perform(request, on: model.conversation, page: page)
        } else if event.type == "upload" || event.type == "preview" {
            attach(event, repo: hub.model(key: event.key)?.conversation.subject?.ref.repo, page: page)
        } else if event.type == "suggest" {
            suggest(event, repo: hub.model(key: event.key)?.conversation.subject?.ref.repo, page: page)
        } else {
            hub.handle(event)
        }
    }

    /// The inbox page's events: a thread's conversation is changed in place, its header edited on GitHub directly.
    func handleInbox(_ event: DiffWebEvent, store: AppStore, hub: ReviewHub) {
        guard let key = event.key, let model = hub.inboxThreads.model(key: key) else {
            if event.type == "copy", let text = event.text { Pasteboard.copy(text) }
            return
        }
        switch event.type {
        case "copy":
            if let text = event.text { Pasteboard.copy(text) }
        case "viewState":
            SavedDrafts.save(event.state, for: key)
        case "conversation":
            if let request = event.request { perform(request, on: model, page: inboxPage) }
        case "upload", "preview":
            attach(event, repo: model.subject?.ref.repo, page: inboxPage)
        case "suggest":
            suggest(event, repo: model.subject?.ref.repo, page: inboxPage)
        case "saveHeader":
            guard let conversation = model.conversation, let title = event.title, let body = event.body else { return }
            let edit: ConversationMutation = conversation.isIssue
                ? .editIssue(id: conversation.id, title: title, body: body)
                : .editPullRequest(id: conversation.id, title: title, body: body)
            Task { _ = await model.perform([edit]) }
        case "merge":
            if case .pullRequest(let ref) = model.subject { store.promptMerge(ref, title: model.conversation?.title ?? "") }
        case "openPullRequest":
            if let url = event.text.flatMap(URL.init(string:)) { openPullRequest(url, hub: hub) }
        case "openReview":
            if let key = event.text { hub.selectListed(key: key) }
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

    /// Hands the page a file at the diff's tip; no text tells it the file couldn't be read.
    private func loadSource(_ event: DiffWebEvent, of model: ReviewModel) {
        guard let path = event.text else { return }
        let context = model.context, tip = model.diff?.tip
        Task {
            var answer: [String: Any] = ["key": event.key ?? "", "path": path, "id": event.id ?? ""]
            if let context, let tip, let text = try? await GitHubWork.$surface.withValue(.diff, operation: {
                try await DiffLoader.source(of: path, at: tip, in: context)
            }) {
                answer["text"] = text
            }
            page.call("sourceDone", answer)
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
                answer["error"] = error.userMessage
            }
            page.call(event.type == "preview" ? "previewDone" : "uploadDone", answer)
        }
    }

    /// Answers an `@`, `#` or `:` typed in a comment box with people, issues or emoji matching what follows it; a failure
    /// answers with none.
    private func suggest(_ event: DiffWebEvent, repo: String?, page: DiffPage) {
        guard let id = event.id, let kind = event.kind else { return }
        let query = event.text ?? ""
        Task {
            let items: [[String: Any]]
            switch kind {
            case "mention":
                var users: [MentionCandidate] = []
                if let repo { users = (try? await ConversationClient.mentionable(repo: repo, query: query)) ?? [] }
                items = users.map { user in
                    var entry: [String: Any] = ["login": user.login]
                    if let name = user.name { entry["name"] = name }
                    if let avatar = user.avatarURL { entry["avatarURL"] = avatar }
                    return entry
                }
            case "issue":
                var issues: [IssueCandidate] = []
                if let repo { issues = (try? await ConversationClient.referable(repo: repo, query: query)) ?? [] }
                items = issues.map { ["number": $0.number, "title": $0.title, "state": $0.state, "isIssue": $0.isIssue] }
            case "emoji":
                let emojis = ConversationClient.matchingEmoji(query, in: (try? await ConversationClient.emojis()) ?? [])
                items = emojis.map { emoji in
                    emoji.glyph.map { ["name": emoji.name, "glyph": $0] } ?? ["name": emoji.name, "imageURL": emoji.imageURL ?? ""]
                }
            default:
                return
            }
            page.call("suggestDone", ["id": id, "kind": kind, "query": query, "items": items] as [String: Any])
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

    /// The selected thread, when it is the only one selected.
    func shownInboxItem(hub: ReviewHub, store: AppStore) -> InboxItem? {
        let ids = hub.selectedInboxIDs
        return ids.count == 1 ? store.inboxItems(ids).first : nil
    }

    /// The review an inbox PR opens in, which the Review menu and the inspector act on.
    func inboxReview(hub: ReviewHub, store: AppStore) -> ReviewModel? {
        shownInboxItem(hub: hub, store: store).flatMap { InboxSubject($0).reviewTarget }.map(hub.model(for:))
    }

    /// The selected review, else the open inbox PR's.
    func shownReview(hub: ReviewHub, store: AppStore) -> ReviewModel? {
        hub.selectedModel ?? inboxReview(hub: hub, store: store)
    }

    /// The GitHub page shown over the review, else the PR.
    func openInBrowser(_ model: ReviewModel) {
        let page = isShowingWebPage(of: model) ? reviewBrowser.currentURL : nil
        if let url = page ?? model.context?.pullRequest?.url { NSWorkspace.shared.open(url) }
    }
}
