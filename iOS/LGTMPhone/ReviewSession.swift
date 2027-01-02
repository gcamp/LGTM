import LGTMSync
import Observation
import UIKit

/// One open review: feeds the page and turns what the user does there into queued actions, the way the Mac's
/// window turns them into GitHub calls and sends.
@MainActor
@Observable
final class ReviewSession {
    let key: String
    let page = ReviewPage()
    private(set) var review: RemoteReview?
    private(set) var loadError: String?
    private(set) var isLoading = false
    var pane = "changes" {
        didSet { page.setPane(pane) }
    }
    /// The user's pick of diff; new commits go back to showing only those, as on the Mac.
    private var picksSinceLastReview = true
    /// The page's comments not yet sent, the Mac's and the phone's.
    private(set) var pendingComments: [JSONValue] = []
    /// A message to Claude being written, kept if its sheet is dismissed.
    var message = ""
    var confirmingMerge = false
    var choosingSnooze = false
    /// The row and inbox thread as they stood before opening marked them read, to say why it was unread.
    private(set) var unreadItem: RemoteIndex.Item?
    private(set) var unreadEntry: RemoteIndex.InboxEntry?
    @ObservationIgnored private let model: PhoneModel
    @ObservationIgnored private var rendered: RemoteReview?
    @ObservationIgnored private var event: RemoteIndex.Event?

    /// Cheap and changes nothing: SwiftUI makes one each time it updates the list under the screen, and keeps the first.
    init(key: String, model: PhoneModel) {
        self.key = key
        self.model = model
        page.onEvent = { [weak self] event in self?.handle(event) }
        noteUnread()
    }

    /// Again when a session prepared ahead opens, since the index may have changed meanwhile.
    func noteUnread() {
        unreadItem = model.index?.item(key: key)
        unreadEntry = model.index?.inboxEntry(reviewKey: key)
        let event = unreadItem?.event ?? unreadEntry.flatMap { entry in entry.url.map { RemoteIndex.Event(url: $0, at: entry.updatedAt) } }
        if event != self.event {
            self.event = event
            page.event = event
        }
    }

    var item: RemoteIndex.Item? { model.index?.item(key: key) }
    var title: String { item?.title ?? model.index?.inboxEntry(reviewKey: key)?.title ?? review?.header?["title"]?.stringValue ?? "Review" }
    /// Claude works on a trial's or pull request's branch; an inbox issue has none.
    var canMessageClaude: Bool { (item?.target ?? model.index?.inboxEntry(reviewKey: key)?.target) != nil }
    var hasConversation: Bool { review?.timeline != nil }
    /// Commits came after the last review and the whole diff is here too, so the user can switch.
    var canToggleSinceLastReview: Bool { review?.canToggleSinceLastReview == true }
    var showsSinceLastReview: Bool {
        get { review?.showsSinceLastReview(picked: picksSinceLastReview) == true }
        set {
            picksSinceLastReview = newValue
            rendered = nil
            if let review { show(review) }
        }
    }
    /// Nil when the user can't change who reviews it.
    var reviewers: RemoteReviewers? { review?.reviewers }
    /// The T3 thread the review's messages go to.
    var thread: T3Thread? { review?.thread }
    /// Its quick action's T3 thread, unless that is the review's own.
    var actionThread: RemoteIndex.ActionThread? { item?.actionThread.flatMap { $0.thread == thread ? nil : $0 } }
    var reviewerChanges: [ReviewerChange] { model.reviewerChanges(for: key) }
    /// The user's own list shows it, it is out for review, and nobody was asked: the Mac's No Reviewer button.
    var needsReviewer: Bool { item != nil && reviewers?.needsReviewer(changes: reviewerChanges) == true }
    /// Changes when the review may have: its document's hash, or for an inbox thread with no row, every new index.
    var version: String? { item?.document?.hash ?? model.index.map { "\($0.generatedAt.timeIntervalSince1970)" } }
    /// An inbox issue's document says it has no diff to switch to.
    var hasChanges: Bool { review?.diff?["diffless"] != .bool(true) }

    /// The user opened it: marks it read and shows the last copy, then what the relay has.
    func load() async {
        model.markRead(key)
        await fetch()
    }

    /// Renders the page at `size` before the screen shows it, without marking the review read.
    func prepare(size: CGSize) async {
        page.webView.frame.size = size
        await fetch()
    }

    private func fetch() async {
        isLoading = true
        defer { isLoading = false }
        if review == nil, let cached = await model.cachedReview(key) { show(cached) }
        do {
            guard let review = try await model.loadReview(key) else {
                loadError = "The Mac hasn't published this review. It sends the inbox first, then unread reviews, what needs you now, your other PRs, and trials by priority. Snoozed reviews wait until they wake."
                return
            }
            loadError = nil
            show(review)
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func show(_ review: RemoteReview) {
        // The description and comments first, as on the Mac; for the first copy only, so the user's pick stands.
        if self.review == nil, review.hasConversation { pane = "conversation" }
        if let previous = self.review, previous.headSha != review.headSha { picksSinceLastReview = true }
        self.review = review
        guard review != rendered else { return }
        rendered = review
        let diff = diff(of: review)
        if diff["patch"] == nil || diff["patch"] == .null, review.timeline != nil { pane = "conversation" }
        page.show(diff: diff, header: review.header.map(Self.readOnly), timeline: review.timeline, pane: pane)
    }

    /// Titles and descriptions are edited on the Mac; the page hides Edit when the header says so.
    static func readOnly(_ header: JSONValue) -> JSONValue {
        guard case .object(var fields) = header else { return header }
        fields["editable"] = .bool(false)
        return .object(fields)
    }

    /// The Mac's document, with the comments typed here still unsent and the page's saved scroll and folds.
    private func diff(of review: RemoteReview) -> JSONValue {
        guard case .object(var diff)? = review.diff(sinceLastReview: showsSinceLastReview) else { return Self.emptyDiff(key) }
        let published = diff["comments"]?.arrayValue ?? []
        let sent = Set(published.filter { !Self.isPending($0) }.compactMap { $0["id"]?.stringValue })
        let drafts = model.draftComments(key).filter { !sent.contains($0["id"]?.stringValue ?? "") }
        let draftIds = Set(drafts.compactMap { $0["id"]?.stringValue })
        let comments = published.filter { !draftIds.contains($0["id"]?.stringValue ?? "") } + drafts
        diff["comments"] = .array(comments)
        diff["viewState"] = model.viewState(key).map(JSONValue.string) ?? .null
        pendingComments = comments.filter(Self.isPending)
        return .object(diff)
    }

    /// What the page needs to show a conversation with no diff.
    static func emptyDiff(_ key: String) -> JSONValue {
        .object([
            "key": .string(key), "version": .int(0), "patch": .null, "comments": .array([]),
            "threads": .object(["key": .string(key), "comments": .array([]), "threads": .object([:]), "overall": .array([])]),
        ])
    }

    static func isPending(_ comment: JSONValue) -> Bool {
        comment["sentAt"] == nil || comment["sentAt"] == .null
    }

    // MARK: - Page events

    private func handle(_ event: JSONValue) {
        switch event["type"]?.stringValue {
        case "comments":
            let comments = event["comments"]?.arrayValue ?? []
            pendingComments = comments.filter(Self.isPending)
            model.setDraftComments(pendingComments, for: key)
        case "viewState":
            model.setViewState(event["state"]?.stringValue, for: key)
        case "view":
            if let view = event["view"]?.stringValue { pane = view }
        case "reply":
            guard let thread = event["id"]?.stringValue, let text = event["text"]?.stringValue else { return }
            model.queue(.reply(thread: thread, text: text), on: key, title: title)
        case "conversation":
            conversation(event["request"])
        case "snooze":
            choosingSnooze = true
        case "merge":
            confirmingMerge = true
        case "copy":
            UIPasteboard.general.string = event["text"]?.stringValue
        case "openPullRequest":
            if let url = event["text"]?.stringValue.flatMap(URL.init(string:)) { UIApplication.shared.open(url) }
        case "openReview":
            // Pushed, so Back returns to the review whose stack it was picked from.
            if let other = event["text"]?.stringValue, model.index?.item(key: other) != nil { model.path.append(other) }
        case "source":
            page.call("sourceDone", ["key": key, "path": event["text"]?.stringValue ?? "", "id": event["id"]?.stringValue ?? ""])
        case "upload":
            page.call("uploadDone", ["id": event["id"]?.stringValue ?? "", "error": "Attachments need the Mac."])
        case "preview":
            page.call("previewDone", ["id": event["id"]?.stringValue ?? "", "error": "Previews need the Mac."])
        case "suggest":
            page.call("suggestDone", [
                "id": event["id"]?.stringValue ?? "", "kind": event["kind"]?.stringValue ?? "",
                "query": event["text"]?.stringValue ?? "", "items": [Any](),
            ] as [String: Any])
        default:
            break
        }
    }

    /// Queues the page's request on the GitHub conversation; the form clears, and the change shows once the Mac ran it.
    private func conversation(_ request: JSONValue?) {
        guard let request, let action = request["action"]?.stringValue else { return }
        let queued = RemoteAction.ConversationRequest(
            action: action, id: request["id"]?.stringValue, kind: request["kind"]?.stringValue,
            body: request["body"]?.stringValue, content: request["content"]?.stringValue, event: request["event"]?.stringValue,
            reason: request["reason"]?.stringValue)
        model.queue(.conversation(queued), on: key, title: title)
        if let token = request["token"]?.stringValue { page.call("actionDone", ["token": token, "ok": true] as [String: Any]) }
    }

    // MARK: - Toolbar actions

    func sendReview(overall: String, toGitHub: Bool) {
        model.queue(.sendReview(comments: pendingComments, overall: overall, toGitHub: toGitHub), on: key, title: title)
        model.setDraftComments([], for: key)
        rendered = nil
        if let review { show(review) }
    }

    func sendMessage() {
        queue(.reply(thread: RemoteAction.overallThread, text: message.trimmingCharacters(in: .whitespacesAndNewlines)))
        message = ""
    }

    func queue(_ kind: RemoteAction.Kind) {
        model.queue(kind, on: key, title: title)
    }
}

private extension RemoteReview {
    /// Its timeline has loaded, not only started to.
    var hasConversation: Bool {
        guard let conversation = timeline?["conversation"] else { return false }
        return conversation != .null
    }
}
