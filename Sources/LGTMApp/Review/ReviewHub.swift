import Foundation
import Observation

/// Where a review stands between the user and Claude.
enum ReviewStatus: Equatable {
    case unreviewed     // no review sent yet
    case waiting        // review sent, branch unchanged since, Claude still on it
    case replied        // Claude answered the last review without committing
    case newCommits     // Claude committed after the last review
}

/// A model per review, so switching keeps its state, and what is known of each: its tip, its status, what Claude is doing.
@MainActor
@Observable
final class ReviewHub {
    /// How many reviews keep their diff in memory; the others reload theirs when shown again.
    static let loadedDiffLimit = 40
    /// Latest known branch tip per review, for the status badges.
    private(set) var tips: [ReviewTarget: String] = [:]
    private(set) var liveSessions: [LiveSession] = []
    /// `reviewedHead` of listed GitHub PRs whose model hasn't loaded, read from `pull_requests`.
    private(set) var draftReviewedHeads: [ReviewTarget: String] = [:]
    /// The main window's "Mark all as done?" dialog, asked from the sidebar or the Inbox menu.
    var confirmingAllInboxDone = false

    let inboxThreads = InboxThreadModel()

    @ObservationIgnored private var models: [ReviewTarget: ReviewModel] = [:]
    /// Reviews shown or prefetched, most recent last, deciding whose diffs stay loaded.
    @ObservationIgnored private var recentlyUsed: [ReviewTarget] = []
    @ObservationIgnored private var isRefreshing = false
    @ObservationIgnored let store: AppStore
    /// Set once at launch, for what Claude is running on inbox threads.
    @ObservationIgnored var quickActions: QuickActionRunner?
    /// A review's GitHub conversation changed, whoever fetched it.
    @ObservationIgnored var onConversationChanged: (@MainActor (ReviewTarget) -> Void)?
    @ObservationIgnored private let fetchConversation: @Sendable (ConversationSubject) async throws -> PRConversation

    let navigation: ReviewNavigation
    @ObservationIgnored private(set) lazy var prefetcher = ReviewPrefetcher(hub: self)

    init(
        store: AppStore, fetchConversation: @escaping @Sendable (ConversationSubject) async throws -> PRConversation = { try await $0.fetch() }
    ) {
        self.store = store
        self.fetchConversation = fetchConversation
        navigation = ReviewNavigation(store: store)
        navigation.onShow = { [weak self] shown in shown.forEach { self?.used($0) } }
        navigation.claudeActiveInbox = { [weak self] items in self?.claudeActiveInbox(items) ?? [] }
        store.onInboxChanged = { [weak self] in
            self?.inboxChanged()
            self?.prefetcher.soon()
        }
        store.onPullRequestsChanged = { [weak self] in self?.prefetcher.soon() }
        inboxThreads.pullRequestConversation = { [weak self] ref in self?.model(for: .pullRequest(ref)).conversation }
    }

    /// The GitHub PRs the sidebar lists, which can be reviewed like drafts.
    private var listedPullRequests: [RemotePR] {
        let sidebar = store.sidebar
        return (sidebar.groups.flatMap(\.items) + sidebar.loose).compactMap { item in
            if case .pullRequest(let pr) = item { return pr }
            return nil
        }
    }

    var selectedModel: ReviewModel? { navigation.selection.map(model(for:)) }

    func model(for target: ReviewTarget) -> ReviewModel {
        if let model = models[target] { return model }
        let model = ReviewModel(
            target: target, tipWatcher: store.tipWatcher, replyStore: store.replyStore, runTracker: store.runTracker,
            conversation: ConversationModel(fetcher: fetchConversation))
        model.conversation.onUpdate = { [store, weak self, weak model] in
            store.noteConversation($0, for: target)
            model?.adoptTitleAndBody(from: $0)
            self?.onConversationChanged?(target)
        }
        models[target] = model
        return model
    }

    /// The review's model when its diff is loaded, without creating one.
    func loadedModel(for target: ReviewTarget) -> ReviewModel? {
        guard let model = models[target], model.diff != nil else { return nil }
        return model
    }

    /// Marks the review as just used, then drops the diffs of those used longest ago past the limit.
    func used(_ target: ReviewTarget) {
        recentlyUsed.removeAll { $0 == target }
        recentlyUsed.append(target)
        recentlyUsed = Array(recentlyUsed.suffix(Self.loadedDiffLimit))
        let keep = Set(recentlyUsed).union(navigation.shownTargets)
        for (target, model) in models where model.diff != nil && !keep.contains(target) {
            noteTip(model.diff?.tip, for: target)
            model.dropDiff()
        }
    }

    /// The review a page event names by its key.
    func model(key: String?) -> ReviewModel? {
        guard let key else { return nil }
        return models.values.first { $0.target.storageKey == key }
    }

    /// Routes a page event to the review it came from, which may no longer be the selected one.
    func handle(_ event: DiffWebEvent) {
        guard let model = model(key: event.key) else { return }
        if event.type == "openProject" {
            navigation.showProject(of: model.target)
        } else if event.type == "snooze" {
            store.snoozePrompt = SnoozePrompt(subjects: [.review(model.target)])
        } else if event.type == "merge", let ref = model.pullRequestRef {
            store.promptMerge(ref, title: model.conversation.conversation?.title ?? model.context?.title ?? "")
        } else {
            model.handle(event)
        }
    }

    /// The review's stack for its header, nil when no trial is in it.
    func stackDocument(of target: ReviewTarget) -> StackDocument? {
        let stacks = store.stacks
        guard let bottom = stacks.chain(of: target).first else { return nil }
        let gitHub = bottom.pullRequest.flatMap { model(for: $0.target).conversation.conversation?.stack }
        return StackDocument(of: target, in: stacks, gitHub: gitHub)
    }

    /// Call when trials or drafts change: drops models of reviews that are gone and picks up record edits.
    func reviewsChanged() {
        let current = navigation.selectable()
        let inboxPullRequests = Set(store.inboxList.compactMap { InboxSubject($0).reviewTarget })
        models = models.filter { current.contains($0.key) || inboxPullRequests.contains($0.key) }
        trialsChanged()
        navigation.rowsChanged()
    }

    private func inboxChanged() {
        if navigation.hasGoneThreads { reviewsChanged() }
        navigation.noteInbox()
    }

    /// Forgets a published or discarded review and selects its neighbour.
    func finished(_ target: ReviewTarget) {
        navigation.leave(target)
        models[target] = nil
        tips[target] = nil
    }

    /// Picks up title/body edits Claude made to trial records through the CLI.
    func trialsChanged() {
        lazy var projects = ProjectStore.loadProjects()
        for (target, model) in models {
            guard let trial = store.trial(target), model.context?.trial != trial else { continue }
            model.refreshTrial(trial, projects: projects)
        }
    }

    /// Whether Claude is busy on the thread's PR, from a quick action or the last review sent.
    func isClaudeActive(on item: InboxItem) -> Bool {
        guard let target = InboxSubject(item).reviewTarget else { return false }
        if quickActions?.activeRun(for: target) != nil { return true }
        switch model(for: target).deliveryPhase {
        case .sending?, .background(nil)?, .background(.working?)?, .background(.blocked?)?: return true
        default: return false
        }
    }

    /// The threads that stay on top of the inbox while Claude works on them.
    func claudeActiveInbox(_ items: [InboxItem]) -> Set<InboxItem.ID> {
        Set(items.filter(isClaudeActive).map(\.id))
    }

    /// Marks the Inbox section's threads done, after the main window's dialog when there are several.
    func markAllInboxDone(_ inbox: InboxPoller) {
        if InboxPoller.confirmsMarkingAllDone(store.inboxList) {
            confirmingAllInboxDone = true
        } else {
            inbox.markAllDone()
        }
    }

    /// GitHub requests CODEOWNERS and auto-assigned teams a moment after a PR opens, after the first fetch saw none.
    func refetchAfterPublish(_ target: ReviewTarget) async {
        for delay in [3, 10] {
            try? await Task.sleep(for: .seconds(delay))
            guard let model = models[target], let ref = model.pullRequestRef else { return }
            await model.conversation.load(ref)
        }
    }

    /// Claude often comments on GitHub just before it replies here, and the next poll can be minutes away.
    func refetchConversation(of storageKey: String) async {
        let listed = store.localTrials.map { ReviewTarget.trial($0.id) } + store.remotePRs.map(\.target)
        guard let target = (listed + models.keys).first(where: { $0.storageKey == storageKey }) else { return }
        let model = model(for: target)
        guard let ref = model.pullRequestRef ?? store.trial(target)?.draftPullRequest else { return }
        await GitHubWork.$purpose.withValue(.prefetch) { await model.conversation.load(ref) }
    }

    func noteTip(_ tip: String?, for target: ReviewTarget) {
        if let tip, tips[target] != tip { tips[target] = tip }
    }

    func reviewedHead(for target: ReviewTarget) -> String? {
        if let head = models[target]?.context?.reviewedHead { return head }
        switch target {
        case .trial(let id): return store.trial(id)?.reviewedHead
        case .pullRequest: return draftReviewedHeads[target]
        }
    }

    func status(for target: ReviewTarget) -> ReviewStatus {
        guard let reviewed = reviewedHead(for: target) else { return .unreviewed }
        guard let tip = tips[target] ?? models[target]?.diff?.tip else { return .waiting }
        guard tip == reviewed else { return .newCommits }
        return model(for: target).claudeAnswered ? .replied : .waiting
    }

    /// Notifies about replies Claude added to a review.
    func repliesArrived(_ storageKey: String, _ replies: [ClaudeReply]) {
        guard let first = replies.first else { return }
        let body = String(first.body.prefix(200))
        if let trial = store.localTrials.first(where: { ReviewTarget.trial($0.id).storageKey == storageKey }) {
            Notifier.post(title: "Claude replied on \(trial.branch)", body: body, url: nil, kind: .claudeReplied)
            PhoneAlerts.post(.claudeReplied(on: trial.branch, review: storageKey))
        } else if let pr = store.remotePRs.first(where: { $0.target.storageKey == storageKey }) {
            Notifier.post(title: "Claude replied on \(pr.headRef)", body: body, url: pr.url, kind: .claudeReplied)
            PhoneAlerts.post(.claudeReplied(on: pr.ref.label, review: storageKey))
        } else if let target = models.keys.first(where: { $0.storageKey == storageKey }),
            case .pullRequest(let ref) = target
        {
            // A PR opened from the inbox is in neither list.
            Notifier.post(
                title: "Claude replied on \(ref)", body: body,
                url: URL(string: "https://github.com/\(ref.repo)/pull/\(ref.number)"), kind: .claudeReplied)
            PhoneAlerts.post(.claudeReplied(on: ref.label, review: storageKey))
        }
    }

    func liveSession(for context: ReviewContext) -> LiveSession? {
        LiveSessionRegistry.session(for: context, among: liveSessions)
    }

    /// Re-reads live sessions and the tips of reviews that have been reviewed, for the badges.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        liveSessions = LiveSessionRegistry.sessions()
        let pullRequests = listedPullRequests
        let stored = PullRequestState.reviewedHeads()
        var heads: [ReviewTarget: String] = [:]
        for pr in pullRequests { heads[pr.target] = stored[pr.ref] }
        // Every row reads this, so writing the same heads back would redraw them all each minute.
        if draftReviewedHeads != heads { draftReviewedHeads = heads }
        let reviewed = store.localTrials.filter { $0.reviewedHead != nil }
        let projects = reviewed.isEmpty ? [] : ProjectStore.loadProjects()
        for trial in reviewed {
            noteTip(await DiffLoader.currentTip(of: ReviewContext.forTrial(trial, projects: projects)), for: .trial(trial.id))
        }
        for pr in pullRequests {
            let target = pr.target
            guard reviewedHead(for: target) != nil else { continue }
            noteTip(await Self.pullRequestTip(pr), for: target)
        }
    }

    /// Off the main actor: locating the clone may scan ~/Dev.
    @concurrent private nonisolated static func pullRequestTip(_ pr: RemotePR) async -> String? {
        await DiffLoader.pullRequestTip(repo: pr.repo, number: pr.number, headRef: pr.headRef, clone: RepoLocator.clone(of: pr.repo))
    }
}
