import Foundation
import Observation

/// Where the last send stands, for the banner above the review and the sidebar row.
enum DeliveryPhase: Equatable {
    case sending(ReviewDestination)
    case live(name: String)
    case background(BackgroundState?)   // nil until the first `claude agents` poll
    case failed(String)

    var isSending: Bool { if case .sending = self { true } else { false } }
}

/// State behind one review: the resolved target, its diff, and the in-progress review. Kept per target across switches.
@MainActor
@Observable
final class ReviewModel {
    let target: ReviewTarget
    private(set) var context: ReviewContext?
    private(set) var diff: LoadedDiff?
    private(set) var diffVersion = 0
    /// The diff's patch without whitespace-only changes, filtered as it loads.
    @ObservationIgnored private var filteredPatch: String?
    /// The diff in the mode not shown, kept for the phone until either diff would differ.
    @ObservationIgnored private var otherDiff: (version: Int, mode: DiffMode, reviewedHead: String?, page: PageDiff?)?
    private(set) var draft: ReviewDraft
    private(set) var isLoading = false
    /// Who started the running load, and who loaded the diff shown, for the wait telemetry.
    @ObservationIgnored private(set) var loadingFor: GitHubWork.Purpose?
    @ObservationIgnored private(set) var diffLoadedBy: GitHubWork.Purpose?
    private(set) var isBusy = false
    private(set) var isPublishing = false
    /// The first step of publishing: Claude is reading what the PR says.
    private(set) var isCleaningUp = false
    /// Why Claude couldn't, which stopped the publish; whoever started it takes this to offer Publish As Is.
    var cleanupFailure: String?
    /// Claude's cleanup, held for the publish right after it.
    @ObservationIgnored private var cleanup: PublishCleanup?
    /// Where the review being sent is going, while it is.
    private(set) var sendingTo: ReviewDestination?
    var isSending: Bool { sendingTo != nil }
    var mode: DiffMode = .full
    var errorMessage: String?
    var statusMessage: String?
    /// The diff's files and the comments it no longer contains, as the page reports them.
    private(set) var files: [DiffFile] = []
    private(set) var outdatedCommentIDs: Set<String> = []
    private(set) var currentFileIndex: Int?
    /// Scroll position, folded files and unsent text the page saved; kept across launches while it has text.
    @ObservationIgnored private(set) var pageState: String?
    /// The PR's GitHub timeline, for the Conversation view.
    let conversation: ConversationModel
    let reviewers = ReviewersModel()

    /// Global so a recreated model never reuses a version the page already rendered for its key.
    private static var nextDiffVersion = 0

    private let tipWatcher: BranchTipWatcher?
    private let replyStore: ReplyStore?
    private let runTracker: BackgroundRunTracker?

    init(
        target: ReviewTarget, tipWatcher: BranchTipWatcher? = nil, replyStore: ReplyStore? = nil,
        runTracker: BackgroundRunTracker? = nil, conversation: ConversationModel = ConversationModel()
    ) {
        self.target = target
        self.conversation = conversation
        self.tipWatcher = tipWatcher
        self.replyStore = replyStore
        self.runTracker = runTracker
        self.draft = ReviewDraft.load(for: target)
        self.chosenDestination = ReviewDestination.chosen(for: target)
        self.chosenAccess = ClaudeAccess.chosen(for: target)
        self.pageState = SavedDrafts.load(target.storageKey)
        if let run = draft.delivery?.run, let at = draft.delivery?.at, Date.now.timeIntervalSince(at) < 12 * 3600 {
            runTracker?.watch(run.jobId, app: run.owner)
        }
    }

    /// Every comment: pending ones and the sent ones that are now threads.
    var comments: [ReviewComment] { draft.comments }
    var pendingCount: Int { draft.pendingCount }
    var pendingLabel: String { pendingCount == 1 ? "1 pending" : "\(pendingCount) pending" }
    var replies: [ClaudeReply] { replyStore?.replies(for: target) ?? [] }

    var unreadReplyCount: Int { replyStore?.unreadCount(for: target) ?? 0 }

    func markRepliesRead() {
        do { try replyStore?.markRead(target) }
        catch { errorMessage = error.userMessage }
    }

    var hasDeliveryReplies: Bool {
        guard let record = draft.delivery else { return false }
        return record.route != .clipboard && replies.count > record.replyCountAtSend
    }

    /// Claude replied to the last send and its run has stopped: the next move is the user's.
    var claudeAnswered: Bool { hasDeliveryReplies && backgroundState?.isActive != true }

    var deliveryPhase: DeliveryPhase? {
        if let sendingTo { return .sending(sendingTo) }
        guard let record = draft.delivery, record.dismissed != true else { return nil }
        if record.route == .clipboard { return .failed(record.failure ?? "the review couldn't be delivered") }
        if hasDeliveryReplies {
            return backgroundState == .blocked ? .background(.blocked) : nil
        }
        if record.route == .background, let jobId = deliveryJobId { return .background(runTracker?.states[jobId]) }
        return .live(name: record.sessionName ?? "Claude")
    }

    /// The background job behind the last delivery, if it went to one (started, resumed or live).
    var deliveryJobId: String? { draft.delivery?.run?.jobId }

    /// The session the last delivery reached, which later sends and "Show in Claude app" go back to.
    var deliverySessionId: String? { draft.delivery?.run?.sessionId ?? draft.delivery?.sessionId }

    var backgroundState: BackgroundState? { deliveryJobId.flatMap { runTracker?.states[$0] } }

    /// The T3 thread the next review goes to, if any; reads T3's database.
    var deliveryThreadId: String? {
        if let threadId = draft.delivery?.run?.threadId { return threadId }
        return context.flatMap { try? LiveSessionDelivery.thread(of: deliveryContext($0), live: nil) }
    }

    /// Why T3 can't say what the delivery's thread is doing.
    var backgroundProblem: String? { deliveryJobId.flatMap { runTracker?.problems[$0] } }

    /// The app running the session the last delivery reached.
    var deliveryApp: AgentApp { draft.delivery?.run?.owner ?? .claude }

    /// Session actions remain available after the delivery banner goes away.
    var canShowInAgentApp: Bool {
        guard !isSending, deliverySessionId != nil || draft.delivery?.run?.threadId != nil else { return false }
        return backgroundState?.isActive != true || deliveryApp == .t3
    }

    /// A trial or a draft; an open, ready PR has nothing left to publish.
    var canPublish: Bool { context.map { $0.pullRequest?.isDraft != false } ?? false }

    /// The GitHub PR behind the review: the PR itself, or the draft a trial mirrors.
    var pullRequestRef: PullRequestRef? {
        switch target {
        case .pullRequest(let ref): ref
        case .trial: context?.trial?.draftPullRequest
        }
    }

    var canToggleSinceLastReview: Bool { diff?.canShowSinceLastReview == true || mode == .sinceLastReview }

    func load() async {
        isLoading = true
        let purpose = GitHubWork.purpose
        loadingFor = purpose
        defer {
            isLoading = false
            loadingFor = nil
        }
        do {
            let target = target, wanted = mode
            let context = try await GitHubWork.$surface.withValue(.diff) { try await ReviewContext.resolve(target) }
            self.context = context
            let loaded = try await GitHubWork.$surface.withValue(.diff) { try await DiffLoader.load(context, mode: wanted) }
            let page = await PageDiff(preparing: loaded)
            diff = page.diff
            filteredPatch = page.filteredPatch
            diffLoadedBy = purpose
            mode = page.diff.mode
            bumpDiffVersion()
            errorMessage = nil
        } catch {
            errorMessage = error.userMessage
        }
    }

    /// Loads on first selection; afterwards only reloads when the branch moved.
    func loadOrRefresh() async {
        if diff == nil {
            guard !isLoading else { return }
            await load()
        } else {
            await reloadIfTipMoved()
        }
    }

    /// The Conversation view needs no diff: before it loads, the page gets a document without a patch.
    func document(for pane: ReviewPane, hidingWhitespace: Bool) -> DiffDocument? {
        if let diff {
            return document(of: PageDiff(diff, filteredPatch: filteredPatch), hidingWhitespace: hidingWhitespace)
        }
        guard pane == .conversation, context != nil || conversation.conversation != nil else { return nil }
        return DiffDocument(
            key: target.storageKey, version: 0, patch: nil, comments: comments, threads: threads, viewState: pageState)
    }

    /// The page's document for `page`, or for a diff that couldn't be read without one.
    func document(of page: PageDiff?, hidingWhitespace: Bool) -> DiffDocument {
        // Versions stay unique per key: each diff gets one for each whitespace setting.
        DiffDocument(
            key: target.storageKey, version: diffVersion * 2 + (hidingWhitespace ? 1 : 0),
            patch: page?.patch(hidingWhitespace: hidingWhitespace), comments: comments, threads: threads,
            viewState: pageState, generated: page?.diff.generated, cut: page?.diff.cut)
    }

    /// The whole diff, and what came after the last review if anything did, both at the commit loaded here. The phone picks
    /// between them itself, whichever one the window shows. Nil before a diff loads.
    func diffsForPhone() async -> (tip: String?, full: PageDiff?, sinceLastReview: PageDiff?)? {
        guard let diff else { return nil }
        let shown = PageDiff(diff, filteredPatch: filteredPatch)
        guard let tip = diff.tip, let context else { return (diff.tip, shown, nil) }
        if diff.mode == .full { return (tip, shown, await otherDiff(.sinceLastReview, at: tip, in: context)) }
        let full = await otherDiff(.full, at: tip, in: context)
        // Sending a review leaves the diff it was about on screen, though nothing came after it yet.
        return (tip, full, context.reviewedHead == diff.from ? shown : nil)
    }

    private func otherDiff(_ mode: DiffMode, at tip: String, in context: ReviewContext) async -> PageDiff? {
        let version = diffVersion, reviewedHead = context.reviewedHead
        if let otherDiff, otherDiff.version == version, otherDiff.mode == mode, otherDiff.reviewedHead == reviewedHead { return otherDiff.page }
        guard let loaded = try? await DiffLoader.load(context, mode: mode, at: tip) else { return nil }
        let page = await PageDiff(preparing: loaded)
        if version == diffVersion, diff != nil { otherDiff = (version, mode, reviewedHead, page) }
        return page
    }

    /// Each sent comment's conversation, and the replies that belong to no comment.
    var threads: DiffThreads {
        var byComment: [String: [DiffThreads.Message]] = [:]
        var overall: [DiffThreads.Message] = []
        let idsByShortId = Dictionary(comments.compactMap { comment in comment.shortId.map { ($0, comment.id) } }) { first, _ in first }
        for (index, reply) in replies.enumerated() {
            let message = DiffThreads.Message(reply: reply, index: index)
            if let shortId = reply.comment, let id = idsByShortId[shortId] {
                byComment[id, default: []].append(message)
            } else {
                overall.append(reply.comment == nil ? message : message.prefixed("[\(reply.comment ?? "")] "))
            }
        }
        for followUp in draft.followUps {
            let message = DiffThreads.Message(followUp: followUp)
            if let shortId = followUp.commentId, let id = idsByShortId[shortId] {
                byComment[id, default: []].append(message)
            } else {
                overall.append(message)
            }
        }
        for key in byComment.keys { byComment[key]?.sort(by: DiffThreads.Message.chronological) }
        overall.sort(by: DiffThreads.Message.chronological)
        return DiffThreads(
            key: target.storageKey, comments: comments, threads: byComment, overall: overall, destination: destination.rawValue,
            access: claudeAccess.rawValue)
    }

    func handle(_ event: DiffWebEvent) {
        switch event.type {
        case "comments":
            if let comments = event.comments { updateComments(comments) }
        case "outline":
            files = event.files ?? []
            outdatedCommentIDs = Set(event.outdated ?? [])
        case "currentFile":
            currentFileIndex = event.index.flatMap { $0 >= 0 ? $0 : nil }
        case "viewState":
            pageState = event.state
            SavedDrafts.save(event.state, for: target.storageKey)
        case "saveHeader":
            if let title = event.title, let body = event.body { saveTitleAndBody(title: title, body: body) }
        case "reply":
            if let id = event.id, let text = event.text { addFollowUp(to: id, text: text, sendNow: event.send == true) }
        case "sendReply":
            if let id = event.id { Task { await sendFollowUps(on: id) } }
        case "access":
            if let access = event.text.flatMap(ClaudeAccess.init(rawValue:)) { setClaudeAccess(access) }
        case "deleteReply":
            if let id = event.id { deleteFollowUp(id) }
        case "deleteComment":
            if let id = event.id { deleteComment(id) }
        case "resolve":
            if let id = event.id { setResolved(id, event.resolved ?? true) }
        default:
            break
        }
    }

    func setMode(_ newMode: DiffMode) async {
        guard newMode != mode else { return }
        mode = newMode
        await load()
    }

    /// Called when the watcher sees the branch move after a sent review.
    func tipMoved(to tip: String?) async {
        guard let tip, let shown = diff?.tip, tip != shown, !isLoading else { return }
        await showNewCommits()
    }

    /// Called when the window becomes key: Claude may have committed while the user was elsewhere.
    func reloadIfTipMoved() async {
        guard let context, let shown = diff?.tip, !isLoading, !isBusy else { return }
        let tip = await GitHubWork.$surface.withValue(.diff) { await DiffLoader.currentTip(of: context) }
        guard let tip, tip != shown else { return }
        await showNewCommits()
    }

    private func showNewCommits() async {
        if context?.reviewedHead != nil { mode = .sinceLastReview }
        await load()
        if diff?.mode == .sinceLastReview { statusMessage = "New commits since your last review" }
    }

    /// Picks up title/body edits Claude made to the registry record without reloading the diff.
    func refreshTrial(_ trial: LocalTrial, projects: [Project]) {
        context = ReviewContext.forTrial(trial, projects: projects)
    }

    /// Takes GitHub's title and body from a fresh conversation, unless an edit kept here waits for publish.
    func adoptTitleAndBody(from github: PRConversation) {
        guard var context, let pullRequest = context.pullRequest, !github.isIssue, !github.title.isEmpty,
              github.title != context.title || github.body != context.body else { return }
        let state = PullRequestState.load(repo: pullRequest.repo, number: pullRequest.number)
        guard state.title == nil, state.body == nil else { return }
        context.title = github.title
        context.body = github.body
        self.context = context
    }

    /// Takes the page's comment list, keeping the ids, send state and resolution only Swift tracks.
    func updateComments(_ incoming: [ReviewComment]) {
        let existing = Dictionary(draft.comments.map { ($0.id, $0) }) { first, _ in first }
        var merged: [ReviewComment] = []
        for var comment in incoming {
            if let stored = existing[comment.id] {
                comment.shortId = stored.shortId
                comment.sentAt = stored.sentAt
                comment.resolved = stored.resolved
            }
            if comment.shortId == nil {
                comment.shortId = "c\(draft.nextCommentNumber)"
                draft.nextCommentNumber += 1
            }
            merged.append(comment)
        }
        // The page only deletes pending comments; a sent thread it no longer shows stays.
        for comment in draft.comments where comment.isSent && !merged.contains(where: { $0.id == comment.id }) {
            merged.append(comment)
        }
        draft.comments = merged
        persistDraft()
    }

    /// Deletes a comment the diff no longer shows, sent or not, with its follow-ups.
    func deleteComment(_ id: String) {
        guard let comment = draft.comments.first(where: { $0.id == id }) else { return }
        draft.comments.removeAll { $0.id == id }
        if let shortId = comment.shortId { draft.followUps.removeAll { $0.commentId == shortId } }
        persistDraft()
    }

    func setResolved(_ id: String, _ resolved: Bool) {
        guard let index = draft.comments.firstIndex(where: { $0.id == id }) else { return }
        draft.comments[index].resolved = resolved ? true : nil
        persistDraft()
    }

    /// The thread id the page gives the main conversation, whose replies are on no comment.
    static let overallThreadID = RemoteAction.overallThread

    /// Saves the reply before attempting immediate delivery so it survives a failed send.
    func addFollowUp(to id: String, text: String, sendNow: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var commentId: String?
        if id != Self.overallThreadID {
            guard let index = draft.comments.firstIndex(where: { $0.id == id }), let shortId = draft.comments[index].shortId else { return }
            commentId = shortId
            draft.comments[index].resolved = nil
        }
        let reply = FollowUp(id: UUID().uuidString, commentId: commentId, text: trimmed, createdAt: .now)
        draft.followUps.append(reply)
        persistDraft()
        if sendNow { Task { await sendFollowUps(on: id, ids: [reply.id]) } }
    }

    func deleteFollowUp(_ id: String) {
        draft.followUps.removeAll { $0.id == id && $0.sentAt == nil }
        persistDraft()
    }

    func updateOverallComment(_ text: String) {
        draft.overallComment = text
        persistDraft()
    }

    func formattedReview() -> String? {
        context.map {
            ReviewFormatter.message(
                for: $0, overall: draft.overallComment, comments: draft.pendingComments, followUps: draft.pendingFollowUps,
                threads: draft.comments, access: claudeAccess)
        }
    }

    /// Delivers the pending comments, follow-ups and overall note; they stay as threads once sent.
    func sendReview() async -> Bool {
        guard !isSending, let message = formattedReview() else { return false }
        guard draft.pendingCount > 0 || draft.hasPendingOverall else {
            errorMessage = ReviewError.nothingToSend.userMessage
            return false
        }
        let commentIds = Set(draft.pendingComments.map(\.id))
        let followUpIds = Set(draft.pendingFollowUps.map(\.id))
        let overall = draft.overallComment.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = overall.isEmpty ? nil : FollowUp(id: UUID().uuidString, commentId: nil, text: overall, createdAt: .now)
        // The overall note becomes a follow-up only once sent; until then it stays in the draft's note.
        if let note { draft.followUps.append(note) }
        guard await deliver(message, comments: commentIds, followUps: followUpIds.union(note.map { [$0.id] } ?? [])) else {
            draft.followUps.removeAll { $0.id == note?.id }
            persistDraft()
            return false
        }
        draft.overallComment = ""
        persistDraft()
        return true
    }

    // MARK: - Destination

    /// The user's pick this review, if any; remembered across launches.
    private(set) var chosenDestination: ReviewDestination?

    /// Only a GitHub PR can take a review on GitHub; a trial, even one mirrored by a draft, talks to Claude.
    var canSubmitToGitHub: Bool {
        if case .pullRequest = target { return true }
        return false
    }

    var destination: ReviewDestination {
        guard canSubmitToGitHub else { return .claude }
        if let chosenDestination { return chosenDestination }
        return ReviewDestination.defaultFor(
            isPullRequest: true, viewerDidAuthor: conversation.conversation?.viewerDidAuthor,
            hasSession: context?.sessionId != nil || deliverySessionId != nil)
    }

    func setDestination(_ destination: ReviewDestination) {
        chosenDestination = destination
        if !Self.keepsPicksInMemory { ReviewDestination.remember(destination, for: target) }
    }

    /// The user's pick of whether Claude may make changes, if any; remembered across launches.
    private(set) var chosenAccess: ClaudeAccess?

    var claudeAccess: ClaudeAccess {
        chosenAccess ?? ClaudeAccess.defaultFor(viewerDidAuthor: canSubmitToGitHub ? conversation.conversation?.viewerDidAuthor : true)
    }

    func setClaudeAccess(_ access: ClaudeAccess) {
        chosenAccess = access
        if !Self.keepsPicksInMemory { ClaudeAccess.remember(access, for: target) }
    }

    /// Debug runs pick a destination without remembering it.
    static var keepsPicksInMemory = false

    /// Posts the pending line comments and the overall note as a GitHub review; Claude's threads stay as they are.
    /// `commit` pins it to a head the user saw elsewhere, e.g. on the phone.
    func submitGitHubReview(event: ConversationMutation.ReviewEvent, commit: String? = nil) async -> Bool {
        guard let ref = pullRequestRef, !isSending else { return false }
        if conversation.conversation == nil { await conversation.load(ref) }
        guard let github = conversation.conversation, !github.id.isEmpty else {
            errorMessage = conversation.errorMessage ?? "Couldn't load the pull request from GitHub."
            return false
        }
        let pending = draft.pendingComments
        let threads = pending.compactMap(DraftReviewThread.init)
        let body = draft.overallComment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !threads.isEmpty || !body.isEmpty || event == .approve else {
            errorMessage = ReviewError.nothingToSend.userMessage
            return false
        }
        sendingTo = .github
        defer { sendingTo = nil }
        let mutation: ConversationMutation = threads.isEmpty
            ? .review(pullRequestId: github.id, event: event, body: body, commit: commit)
            : .submitReview(pullRequestId: github.id, event: event, body: body, threads: threads, commit: commit)
        guard await conversation.perform([mutation]) else {
            errorMessage = conversation.actionError
            conversation.actionError = nil
            return false
        }
        let sent = Set(pending.map(\.id))
        draft.comments.removeAll { sent.contains($0.id) }
        draft.overallComment = ""
        persistDraft()
        statusMessage = threads.isEmpty ? "Submitted your review on GitHub."
            : "Submitted your review with \(threads.count == 1 ? "1 comment" : "\(threads.count) comments") on GitHub."
        if let context, let tip = diff?.tip { try? recordReviewedHead(tip, context: context) }
        return true
    }

    /// Sends just the queued replies on one thread.
    func sendFollowUps(on id: String, ids: Set<String>? = nil) async {
        guard let context else { return }
        let thread = draft.comments.first { $0.id == id }
        guard thread?.shortId != nil || id == Self.overallThreadID else { return }
        let queued = draft.pendingFollowUps.filter { $0.commentId == thread?.shortId && (ids?.contains($0.id) ?? true) }
        guard !queued.isEmpty else { return }
        guard !isSending else {
            errorMessage = "A review is already sending. Your reply is queued."
            return
        }
        let message = thread.map { ReviewFormatter.followUp(for: context, thread: $0, followUps: queued, access: claudeAccess) }
            ?? ReviewFormatter.overallReply(for: context, followUps: queued, access: claudeAccess)
        _ = await deliver(message, comments: [], followUps: Set(queued.map(\.id)), replyThreadID: id)
    }

    /// Sends `message`, then marks what it carried as sent and records the reviewed head; failures keep it all pending.
    private func deliver(
        _ message: String, comments commentIds: Set<String>, followUps followUpIds: Set<String>, replyThreadID: String? = nil
    ) async -> Bool {
        guard let context, !isSending else { return false }
        sendingTo = .claude
        defer { sendingTo = nil }
        let replyCount = replies.count
        let result: DeliveryResult
        do {
            result = try await ReviewDeliveries.current.deliver(message, to: deliveryContext(context))
        } catch {
            result = .clipboard(reason: error.userMessage)
        }
        var delivery = record(for: result, replyCount: replyCount)
        if case .clipboard = result {
            if let replyThreadID {
                delivery.failedReplyThreadID = replyThreadID
                delivery.failedReplyIDs = followUpIds
                delivery.sessionId = deliverySessionId
                delivery.run = draft.delivery?.run
            }
            draft.delivery = delivery
            persistDraft()
            return false
        }
        draft.delivery = delivery
        markSent(comments: commentIds, followUps: followUpIds)
        draft.lastSentMessage = message
        draft.lastSentAt = .now
        persistDraft()
        if let run = draft.delivery?.run { runTracker?.track(run.jobId, app: run.owner) }
        do {
            if let tip = diff?.tip { try recordReviewedHead(tip, context: context) }
        } catch {
            errorMessage = error.userMessage
        }
        if let tip = diff?.tip { tipWatcher?.reviewSent(context, tip: tip) }
        return true
    }

    /// Later sends go back to the session the last one reached, which may be a background copy.
    private func deliveryContext(_ context: ReviewContext) -> ReviewContext {
        var context = context
        let threadId = draft.delivery?.run?.threadId
        if deliverySessionId != nil || threadId != nil { context.threadId = threadId }
        if let sessionId = deliverySessionId { context.sessionId = sessionId }
        return context
    }

    private func record(for result: DeliveryResult, replyCount: Int) -> DeliveryRecord {
        switch result {
        case .live(let name, let sessionId, let jobId):
            let run = jobId.map { BackgroundRun(jobId: $0, sessionId: sessionId, directory: context?.workingDirectory ?? "", resumed: true) }
            return DeliveryRecord(route: .live, at: .now, sessionName: name, sessionId: sessionId, run: run, replyCountAtSend: replyCount)
        case .background(let run):
            return DeliveryRecord(route: .background, at: .now, sessionId: run.sessionId, run: run, replyCountAtSend: replyCount)
        case .clipboard(let reason):
            return DeliveryRecord(route: .clipboard, at: .now, failure: reason, replyCountAtSend: replyCount)
        }
    }

    private func markSent(comments commentIds: Set<String>, followUps followUpIds: Set<String>) {
        for index in draft.comments.indices where commentIds.contains(draft.comments[index].id) {
            draft.comments[index].sentAt = .now
        }
        for index in draft.followUps.indices where followUpIds.contains(draft.followUps[index].id) {
            draft.followUps[index].sentAt = .now
        }
    }

    func retryFailedDelivery() async {
        if let threadID = draft.delivery?.failedReplyThreadID, let ids = draft.delivery?.failedReplyIDs {
            await sendFollowUps(on: threadID, ids: ids)
        } else {
            _ = await sendReview()
        }
    }

    /// After a failed delivery: the user pasted the message from the clipboard themselves.
    func markFailedReviewSent() {
        if let ids = draft.delivery?.failedReplyIDs {
            markSent(comments: [], followUps: ids)
            draft.delivery?.dismissed = true
            persistDraft()
            return
        }
        let overall = draft.overallComment.trimmingCharacters(in: .whitespacesAndNewlines)
        if !overall.isEmpty {
            draft.followUps.append(FollowUp(id: UUID().uuidString, commentId: nil, text: overall, createdAt: .now))
            draft.overallComment = ""
        }
        markSent(comments: Set(draft.pendingComments.map(\.id)), followUps: Set(draft.pendingFollowUps.map(\.id)))
        draft.delivery = nil
        persistDraft()
    }

    func dismissDelivery() {
        draft.delivery?.dismissed = true
        persistDraft()
    }

    /// Opens the session in the app that runs it: the Claude desktop app, or T3 Code.
    func showInAgentApp() async {
        guard deliverySessionId != nil || draft.delivery?.run?.threadId != nil else { return }
        do {
            try await SessionOpener.open(sessionId: deliverySessionId, threadId: draft.delivery?.run?.threadId)
        } catch {
            errorMessage = error.userMessage
        }
    }

    /// A ready PR has no publish step to carry the edit, so it goes to GitHub right away.
    var editsTitleOnGitHub: Bool {
        guard context?.pullRequest != nil, let github = conversation.conversation else { return false }
        return !(github.isDraft && github.state == "OPEN")
    }

    func saveTitleAndBody(title: String, body: String) {
        guard var context else { return }
        if editsTitleOnGitHub, let github = conversation.conversation, let pullRequest = context.pullRequest {
            context.title = title
            context.body = body
            self.context = context
            var state = PullRequestState.load(repo: pullRequest.repo, number: pullRequest.number)
            state.title = nil
            state.body = nil
            try? state.save(repo: pullRequest.repo, number: pullRequest.number)
            Task { _ = await conversation.perform([.editPullRequest(id: github.id, title: title, body: body)]) }
            return
        }
        do {
            if var trial = context.trial {
                trial.title = title
                trial.body = body
                try TrialStore.save(trial)
                context = ReviewContext.forTrial(trial)
            } else if let pullRequest = context.pullRequest {
                var state = PullRequestState.load(repo: pullRequest.repo, number: pullRequest.number)
                state.title = title
                state.body = body
                try state.save(repo: pullRequest.repo, number: pullRequest.number)
                context.title = title
                context.body = body
            }
            self.context = context
        } catch {
            errorMessage = error.userMessage
        }
    }

    /// Has Claude read what the PR would say and keeps its cleanup for `publish`; false, with `cleanupFailure`, if it can't.
    /// `names` saves loading them for each of many reviews.
    func cleanUp(names: [NamedBranch]? = nil) async -> Bool {
        isBusy = true
        isPublishing = true
        isCleaningUp = true
        defer { isBusy = false; isPublishing = false; isCleaningUp = false }
        cleanup = nil
        cleanupFailure = nil
        do {
            // A trial is read again, since its record is local and may have changed since the review opened.
            if context == nil || context?.trial != nil { context = try await ReviewContext.resolve(target) }
            guard let context else { return false }
            let known = if let names { names } else { await NamedBranch.load() }
            cleanup = try await PublishCleanup.run(context, names: known)
            return true
        } catch {
            cleanupFailure = error.userMessage
            return false
        }
    }

    func dropCleanup() {
        cleanup = nil
    }

    /// The PR's URL once published, and a warning when it was published but something needs a look.
    /// Claude cleans up what it says first, unless `asIs` or `cleanUp` did already; nothing goes out if that fails.
    /// Resolves the context first when the review was never opened, as when publishing from the sidebar.
    func publish(asIs: Bool = false) async -> (url: URL, warning: String?)? {
        if !asIs, cleanup == nil, await !cleanUp() { return nil }
        isBusy = true
        isPublishing = true
        defer { isBusy = false; isPublishing = false }
        let cleanup = asIs ? nil : self.cleanup
        self.cleanup = nil
        var warnings: [String] = []
        do {
            if context == nil { context = try await ReviewContext.resolve(target) }
            if let cleanup { warnings = try await apply(cleanup) }
            guard let context else { return nil }
            var published: URL?
            do {
                published = try await Publishing.publish(context)
            } catch PublishingError.reviewersNotRequested(let logins, let url?, let message) {
                warnings.insert(PublishingError.reviewersNotRequested(logins, url: url, message).description, at: 0)
                published = url
            }
            guard let url = published else { return nil }
            if let ref = PullRequestRef.parse(url.absoluteString), let warning = await StackLinking.link(ref, branch: context.branch) {
                warnings.append(warning)
            }
            return (url, warnings.isEmpty ? nil : warnings.joined(separator: "\n\n"))
        } catch PublishCleanupError.changed {
            cleanupFailure = PublishCleanupError.changed.description
            return nil
        } catch {
            errorMessage = error.userMessage
            return nil
        }
    }

    /// Returns what Claude found and LGTM couldn't clean.
    private func apply(_ cleanup: PublishCleanup) async throws -> [String] {
        var warnings: [String] = []
        if let trial = context?.trial {
            warnings = try await Publishing.apply(cleanup, to: trial)
            context = try await ReviewContext.resolve(target)
        } else {
            // A draft is on GitHub already, commits included.
            warnings += [cleanup.commitWarning].compactMap(\.self)
            if cleanup.title != context?.title || cleanup.body != context?.body {
                saveTitleAndBody(title: cleanup.title, body: cleanup.body)
            }
        }
        return warnings + [cleanup.codeWarning].compactMap(\.self)
    }

    func discard(_ options: Publishing.DiscardOptions) async -> Bool {
        guard let context else { return false }
        isBusy = true
        defer { isBusy = false }
        do {
            try await Publishing.discard(context, options: options)
            return true
        } catch {
            errorMessage = error.userMessage
            return false
        }
    }

    private func recordReviewedHead(_ tip: String, context: ReviewContext) throws {
        if case .trial(let id) = target, var trial = TrialStore.record(id) {
            trial.reviewedHead = tip
            try TrialStore.save(trial)
            self.context = ReviewContext.forTrial(trial)
        } else if let pullRequest = context.pullRequest {
            var state = PullRequestState.load(repo: pullRequest.repo, number: pullRequest.number)
            state.reviewedHead = tip
            try state.save(repo: pullRequest.repo, number: pullRequest.number)
            self.context?.reviewedHead = tip
        }
    }

    /// Frees the diff of a review not shown lately; showing it again reloads it.
    func dropDiff() {
        guard diff != nil, !isLoading, !isBusy else { return }
        diff = nil
        filteredPatch = nil
        otherDiff = nil
    }

    private func bumpDiffVersion() {
        Self.nextDiffVersion += 1
        diffVersion = Self.nextDiffVersion
    }

    private func persistDraft() {
        do {
            try draft.save(for: target)
        } catch {
            errorMessage = error.userMessage
        }
    }
}
