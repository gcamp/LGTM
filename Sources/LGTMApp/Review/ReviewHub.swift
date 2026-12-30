import Foundation
import Observation

/// Where a review stands between the user and Claude.
enum ReviewStatus: Equatable {
    case unreviewed     // no review sent yet
    case waiting        // review sent, branch unchanged since, Claude still on it
    case replied        // Claude answered the last review without committing
    case newCommits     // Claude committed after the last review
}

/// A sidebar row: a review, a project's or group's header, which shows its page, or an inbox notification.
enum SidebarSelection: Hashable, Codable {
    case review(ReviewTarget)
    case project(ProjectID)
    case group(ReviewGroup.ID)
    case inbox(InboxItem.ID)

    var reviewTarget: ReviewTarget? {
        if case .review(let target) = self { return target }
        return nil
    }
}

/// An inbox thread to show as a page in the main window; `serial` tells opening it again apart.
struct InboxOpening: Equatable {
    var id: InboxItem.ID
    var serial: Int
}

/// The reviews the main window lists, which one is selected, and a model per review so switching keeps its state.
@MainActor
@Observable
final class ReviewHub {
    var selectedItems: Set<SidebarSelection> = [] {
        didSet {
            if !selectedItems.isEmpty { selectsFirstReview = false }
            shownTargets.forEach(used)
        }
    }
    /// Only a launch opens on the first review; after that, a selection that empties stays empty.
    @ObservationIgnored private var selectsFirstReview = true
    /// How many reviews keep their diff in memory; the others reload theirs when shown again.
    static let loadedDiffLimit = 40
    /// Latest known branch tip per review, for the status badges.
    private(set) var tips: [ReviewTarget: String] = [:]
    private(set) var liveSessions: [LiveSession] = []
    /// `reviewedHead` of listed GitHub PRs whose model hasn't loaded, read from `pull_requests`.
    private(set) var draftReviewedHeads: [ReviewTarget: String] = [:]
    private(set) var inboxOpening: InboxOpening?
    /// Reviews a batch publish has queued or is publishing, so a second request can't publish them twice.
    private(set) var publishing: Set<ReviewTarget> = []
    /// The main window's "Mark all as done?" dialog, asked from the sidebar or the Inbox menu.
    var confirmingAllInboxDone = false
    /// What the sidebar's search field holds; this launch only.
    var sidebarQuery = ""
    /// Bumped by Search Sidebar (⇧⌘F) to put focus in the sidebar's search field.
    private(set) var sidebarSearchRequest = 0

    func focusSidebarSearch() {
        sidebarSearchRequest += 1
    }
    /// The review rows the sidebar shows, in its order, for Next/Previous Review.
    @ObservationIgnored var sidebarOrder: [ReviewTarget] = []

    let inboxThreads = InboxThreadModel()
    /// Set by the app and by an open window; tests and debug commands that only read lists fetch nothing ahead.
    @ObservationIgnored var prefetches = false
    @ObservationIgnored private let prefetcher = ConversationPrefetcher()
    @ObservationIgnored private let prefetchDebouncer = Debouncer()
    /// The threads and selection last prefetched around.
    @ObservationIgnored private var prefetchedInbox: [String]?
    /// How many of the user's own PRs keep their conversation ready.
    static let prefetchedReviewLimit = 60

    @ObservationIgnored private var models: [ReviewTarget: ReviewModel] = [:]
    /// Reviews shown or prefetched, most recent last, deciding whose diffs stay loaded.
    @ObservationIgnored private var recentlyUsed: [ReviewTarget] = []
    @ObservationIgnored private var isRefreshing = false
    /// The inbox before its latest change, to select a removed notification's neighbour.
    @ObservationIgnored private var lastInbox: [InboxItem] = []
    @ObservationIgnored let store: AppStore
    /// Set once at launch, for what Claude is running on inbox threads.
    @ObservationIgnored var quickActions: QuickActionRunner?
    /// Last run's selection, until its row shows up, the user picks another, or launch is long past.
    @ObservationIgnored private var selectionToRestore = LastSelection.load()
    @ObservationIgnored private let restoreDeadline = Date.now.addingTimeInterval(30)
    /// A deep link's row not listed yet, such as a trial registered a moment ago, and when to give up on it.
    @ObservationIgnored private var pendingLink: (item: SidebarSelection, deadline: Date)?

    init(store: AppStore) {
        self.store = store
        store.onInboxChanged = { [weak self] in
            self?.inboxChanged()
            self?.prefetchSoon()
        }
        store.onPullRequestsChanged = { [weak self] in self?.prefetchSoon() }
        inboxThreads.pullRequestConversation = { [weak self] ref in self?.model(for: .pullRequest(ref)).conversation }
    }

    /// The selected review when exactly one row is selected and it is a review.
    var selection: ReviewTarget? {
        get {
            guard selectedItems.count == 1, case .review(let target)? = selectedItems.first else { return nil }
            return target
        }
        set { selectedItems = newValue.map { [.review($0)] } ?? [] }
    }

    var selectedProject: ProjectID? {
        get {
            guard selectedItems.count == 1, case .project(let id)? = selectedItems.first else { return nil }
            return id
        }
        set { selectedItems = newValue.map { [.project($0)] } ?? [] }
    }

    var selectedGroup: ReviewGroup.ID? {
        guard selectedItems.count == 1, case .group(let id)? = selectedItems.first else { return nil }
        return id
    }

    /// Selected inbox notifications, when only notifications are selected.
    var selectedInboxIDs: [InboxItem.ID] {
        let ids = selectedItems.compactMap { item -> InboxItem.ID? in
            if case .inbox(let id) = item { return id }
            return nil
        }
        return ids.count == selectedItems.count ? ids : []
    }

    /// A PR opened from History, which stays selected though no sidebar row lists it.
    @ObservationIgnored private var visited: ReviewTarget?

    func visit(_ target: ReviewTarget) {
        visited = target
        selection = target
    }

    /// Selects the thread and shows its page in the main window, which marks it read.
    func openInbox(_ id: InboxItem.ID) {
        selectedItems = [.inbox(id)]
        inboxOpening = InboxOpening(id: id, serial: (inboxOpening?.serial ?? 0) + 1)
    }

    /// Every review in sidebar order, collapsed projects included.
    var targets: [ReviewTarget] {
        let sidebar = store.sidebar
        return (sidebar.groups.flatMap(\.items) + sidebar.loose).map(\.target)
    }

    /// The GitHub PRs the sidebar lists, which can be reviewed like drafts.
    private var listedPullRequests: [RemotePR] {
        let sidebar = store.sidebar
        return (sidebar.groups.flatMap(\.items) + sidebar.loose).compactMap { item in
            if case .pullRequest(let pr) = item { return pr }
            return nil
        }
    }

    var selectedModel: ReviewModel? { selection.map(model(for:)) }

    func model(for target: ReviewTarget) -> ReviewModel {
        if let model = models[target] { return model }
        let model = ReviewModel(
            target: target, tipWatcher: store.tipWatcher, replyStore: store.replyStore, runTracker: store.runTracker)
        model.conversation.onUpdate = { [store, weak model] in
            store.noteConversation($0, for: target)
            model?.adoptTitleAndBody(from: $0)
        }
        models[target] = model
        return model
    }

    /// The review's model when its diff is loaded, without creating one.
    func loadedModel(for target: ReviewTarget) -> ReviewModel? {
        guard let model = models[target], model.diff != nil else { return nil }
        return model
    }

    /// The reviews on screen: the selected row's, or the selected inbox threads' PRs.
    private var shownTargets: [ReviewTarget] {
        if let selection { return [selection] }
        let ids = Set(selectedInboxIDs)
        return store.inbox.filter { ids.contains($0.id) }.compactMap { InboxSubject($0).reviewTarget }
    }

    /// Marks the review as just used, then drops the diffs of those used longest ago past the limit.
    private func used(_ target: ReviewTarget) {
        recentlyUsed.removeAll { $0 == target }
        recentlyUsed.append(target)
        recentlyUsed = Array(recentlyUsed.suffix(Self.loadedDiffLimit))
        let keep = Set(recentlyUsed).union(shownTargets)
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
            showProject(of: model.target)
        } else if event.type == "snooze" {
            store.snoozePrompt = SnoozePrompt(targets: [model.target])
        } else if event.type == "merge", let ref = model.pullRequestRef {
            store.promptMerge(ref, title: model.conversation.conversation?.title ?? model.context?.title ?? "")
        } else {
            model.handle(event)
        }
    }

    /// The project holding the selected review, for the header link, the inspector and "Show Project Notes".
    var selectedReviewProject: Project? {
        selection.flatMap(store.project(for:))
    }

    /// Selects the PR's review when the sidebar lists it.
    func selectListed(_ ref: PullRequestRef) -> Bool {
        guard store.listedPR(.pullRequest(ref)) != nil else { return false }
        selection = .pullRequest(ref)
        return true
    }

    /// A review picked from a stack's menu, by its `ReviewTarget.storageKey`.
    func selectListed(key: String) {
        if let item = store.sidebar.items.first(where: { $0.target.storageKey == key }) { selection = item.target }
    }

    /// The review's stack for its header, nil when no trial is in it.
    func stackDocument(of target: ReviewTarget) -> StackDocument? {
        let stacks = store.stacks
        guard let bottom = stacks.chain(of: target).first else { return nil }
        let gitHub = bottom.pullRequest.flatMap { model(for: $0.target).conversation.conversation?.stack }
        return StackDocument(of: target, in: stacks, gitHub: gitHub)
    }

    /// Selects the row now, or once it is listed if it shows up within a minute.
    func open(_ item: SidebarSelection) {
        selectionToRestore = nil
        if isListed(item, reviews: Set(targets), projects: Set(store.projects.map(\.id))) {
            pendingLink = nil
            selectedItems = [item]
        } else {
            pendingLink = (item, Date.now.addingTimeInterval(60))
        }
    }

    func showProject(of target: ReviewTarget) {
        if let id = store.project(for: target)?.id { selectedProject = id }
    }

    /// Picks up title/body edits Claude made to trial records through the CLI.
    func trialsChanged() {
        lazy var projects = ProjectStore.loadProjects()
        for (target, model) in models {
            guard let trial = store.trial(target), model.context?.trial != trial else { continue }
            model.refreshTrial(trial, projects: projects)
        }
    }

    private func isListed(_ item: SidebarSelection, reviews: Set<ReviewTarget>, projects: Set<ProjectID>) -> Bool {
        switch item {
        case .review(let target): reviews.contains(target)
        case .project(let id): projects.contains(id)
        case .group(let id): store.sidebar.reviewGroup(id) != nil
        case .inbox: false
        }
    }

    /// Call when trials or drafts change: drops models of reviews that are gone and picks up record edits.
    func reviewsChanged() {
        if let visited, !selectedItems.contains(.review(visited)) { self.visited = nil }
        let current = Set(targets).union(visited.map { [$0] } ?? [])
        let inboxPullRequests = Set(store.inboxList.compactMap { InboxSubject($0).reviewTarget })
        models = models.filter { current.contains($0.key) || inboxPullRequests.contains($0.key) }
        trialsChanged()
        let projects = Set(store.projects.map(\.id))
        let list = store.inboxList
        let inbox = Set(list.map(\.id))
        let folding = store.inboxFolding
        let selectedInbox = Set(selectedInboxIDs)
        let gone = selectedInbox.subtracting(inbox)
        // The neighbour as the sidebar showed it, never a thread the filter or the footer hides.
        let nextInbox = InboxRows.successor(of: gone, in: inboxRowOrder(lastInbox, selected: selectedInbox), listed: inbox)
        defer { lastInbox = list }
        // A selected thread whose PR got a row hands the selection to that row.
        selectedItems = Set(selectedItems.compactMap { item in
            switch item {
            case .review(let target): current.contains(target) ? item : nil
            case .project(let id): projects.contains(id) ? item : nil
            case .group(let id): store.sidebar.reviewGroup(id) != nil ? item : nil
            case .inbox(let id):
                inbox.contains(id) ? item : folding.row(of: id).flatMap { current.contains($0) ? .review($0) : nil }
            }
        })
        if let link = pendingLink {
            if Date.now > link.deadline {
                pendingLink = nil
            } else if isListed(link.item, reviews: current, projects: projects) {
                pendingLink = nil
                selectedItems = [link.item]
                return
            }
        }
        if let restoring = selectionToRestore {
            if !selectedItems.isEmpty || Date.now > restoreDeadline {
                selectionToRestore = nil
            } else if isListed(restoring, reviews: current, projects: projects) {
                selectionToRestore = nil
                selectedItems = [restoring]
                return
            }
        }
        guard selectedItems.isEmpty else { return }
        // A notification marked done hands the selection to the next one, so ⇧⌘D can work down the inbox.
        if let next = nextInbox {
            selectedItems = [.inbox(next)]
        } else if selectsFirstReview {
            selection = targets.first
        }
    }

    /// Keeps `lastInbox` current when threads are only read, so one that folded away can't take the selection.
    private func inboxChanged() {
        leaveGoneThreads()
        lastInbox = store.inboxList
    }

    /// Moves the selection off threads that left the inbox at once: a view update in between would tear the review pane
    /// and its toolbar down for "Not in the inbox anymore", then build them again for the next thread.
    private func leaveGoneThreads() {
        let selected = selectedInboxIDs
        guard !selected.isEmpty else { return }
        let listed = Set(store.inboxList.map(\.id))
        if !selected.allSatisfy(listed.contains) { reviewsChanged() }
    }

    /// The inbox's rows in the order the sidebar lists them.
    private func inboxRowOrder(_ items: [InboxItem], selected: Set<InboxItem.ID>) -> [InboxItem.ID] {
        let search = SidebarSearch(sidebarQuery)
        let filter = SidebarFilter(rawValue: UserDefaults.standard.string(forKey: SidebarFilter.storageKey) ?? "")
        let selected = selected.union(unreadReplyInbox(items))
        let items = filter.inbox(items, selected: selected)
        if search.isActive { return items.filter(search.matches).map(\.id) }
        let showsRead = UserDefaults.standard.bool(forKey: InboxRows.showsReadKey)
        return InboxRows(items, selected: selected, active: claudeActiveInbox(items)).order(showsRead: showsRead)
    }

    func hasUnreadReplies(_ target: ReviewTarget) -> Bool { store.replyStore.unreadCount(for: target) > 0 }

    /// Keep unread Claude replies visible independently of GitHub's notification state.
    func unreadReplyInbox(_ items: [InboxItem]) -> Set<InboxItem.ID> {
        Set(items.compactMap { item in
            guard let target = InboxSubject(item).reviewTarget, hasUnreadReplies(target) else { return nil }
            return item.id
        })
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

    /// Gets ready what the user is likely to open next, with or without a window: it opens on what just notified them.
    func prefetchSoon() {
        guard prefetches else { return }
        prefetchDebouncer.schedule { [weak self] in self?.prefetch() }
    }

    private func prefetch() {
        let list = store.inboxList
        inboxThreads.keep(list)
        let selected = selectedInboxIDs.first
        // In the sidebar's order, so with nothing selected the first row comes first; the read ones it folds away go last.
        let places = Dictionary(
            inboxRowOrder(list, selected: Set(selectedInboxIDs)).enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let ordered = list.enumerated().sorted {
            (places[$0.element.id] ?? .max, $0.offset) < (places[$1.element.id] ?? .max, $1.offset)
        }.map(\.element)
        let rows = reviewRequests()
        prefetcher.prefetch(rows.notified + inboxThreads.prefetchRequests(ordered, around: selected) + rows.others)
        let key = list.compactMap(\.detailsKey) + [selected ?? ""]
        if prefetchedInbox != key {
            prefetchedInbox = key
            prefetchInboxNeighbors()
        }
    }

    /// The sidebar's own PRs, and the drafts trials mirror: those with an unread notification, then the rest.
    private func reviewRequests() -> (notified: [ConversationPrefetcher.Request], others: [ConversationPrefetcher.Request]) {
        let sidebar = store.sidebar
        let unread = store.inboxFolding.unreadRows
        var notified: [ConversationPrefetcher.Request] = []
        var others: [ConversationPrefetcher.Request] = []
        for item in sidebar.groups.flatMap(\.items) + sidebar.loose where !store.isSnoozed(item.target) {
            if notified.count + others.count == Self.prefetchedReviewLimit { break }
            let ref: PullRequestRef
            switch item {
            case .pullRequest(let pr): ref = pr.ref
            case .trial(let trial):
                guard let draft = trial.draftPullRequest else { continue }
                ref = draft
            }
            let listed = store.listedPR(.pullRequest(ref))
            let (updatedAt, status) = (listed?.updatedAt, listed?.status)
            let conversation = model(for: item.target).conversation
            let request = ConversationPrefetcher.Request(
                ref, updatedAt: updatedAt, status: status, isCurrent: conversation.isCurrent(asOf: updatedAt, status: status)
            ) {
                await conversation.loadIfStale(ref, updatedAt: updatedAt, status: status)
            }
            if unread.contains(item.target) { notified.append(request) } else { others.append(request) }
        }
        return (notified, others)
    }

    /// Loads the reviews of the inbox PRs around the selected thread, so working down the inbox never waits on a diff;
    /// with none selected, the first one's.
    private func prefetchInboxNeighbors() {
        let selected = Set(selectedInboxIDs)
        guard selected.count <= 1 else { return }
        let list = store.inboxList
        let order = inboxRowOrder(list, selected: selected)
        guard !order.isEmpty else { return }
        let index = order.firstIndex(where: selected.contains) ?? 0
        let pullRequests = Dictionary(
            list.compactMap { item in InboxSubject(item).reviewTarget.map { (item.id, $0) } }, uniquingKeysWith: { first, _ in first })
        let below = order[index...].compactMap { pullRequests[$0] }.prefix(selected.isEmpty ? 1 : 3)
        let above = order[..<index].reversed().compactMap { pullRequests[$0] }.prefix(1)
        for target in below + above {
            used(target)
            let model = model(for: target)
            if model.diff == nil, model.errorMessage == nil, !model.isLoading {
                Task { await GitHubWork.$purpose.withValue(.prefetch) { await model.loadOrRefresh() } }
            }
        }
    }

    /// Forgets a published or discarded review and selects its neighbour.
    func finished(_ target: ReviewTarget) {
        let list = targets
        if selection == target, let index = list.firstIndex(of: target) {
            let remaining = list.filter { $0 != target }
            selection = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)]
        }
        models[target] = nil
        tips[target] = nil
    }

    /// Lists the PR a trial or draft became in its place, though search lags; nil when it can't be built.
    func published(_ target: ReviewTarget, context: ReviewContext, at url: URL) -> RemotePR? {
        finished(target)
        let listed = PullRequestRef.parse(url.absoluteString).flatMap { store.listedPR(.pullRequest($0)) }
        guard let pr = RemotePR.published(at: url, context: context, listed: listed) else { return nil }
        store.notePublished(pr)
        Task { await refetchAfterPublish(pr.target) }
        return pr
    }

    /// Several selected reviews, in sidebar order, when every selected row is a trial or draft not already publishing.
    var publishableSelection: [ReviewTarget] {
        let targets = selectedItems.compactMap(\.reviewTarget)
        guard targets.count > 1, targets.count == selectedItems.count, targets.allSatisfy(store.isPublishable),
              publishing.isDisjoint(with: targets)
        else { return [] }
        return inSidebarOrder(targets)
    }

    /// What a batch publish opened, and why any item failed or only partly worked.
    struct PublishOutcome {
        var published: [RemotePR] = []
        var problems: [String] = []
        /// What stayed unpublished because Claude couldn't clean it up, and can go out as it is.
        var uncleaned: [ReviewTarget] = []
    }

    /// Publishes each in sidebar order, after the trial it is stacked on. Claude first cleans up what they all say, unless
    /// `asIs`; if it can't for one, none goes out. A review published alone keeps the selection as its PR.
    func publish(_ targets: [ReviewTarget], asIs: Bool = false) async -> PublishOutcome {
        let targets = basesFirst(inSidebarOrder(targets.filter { !publishing.contains($0) }))
        publishing.formUnion(targets)
        defer { publishing.subtract(targets) }
        var outcome = PublishOutcome()
        if !asIs {
            let failures = await cleanUp(targets)
            guard failures.isEmpty else {
                outcome.problems = failures
                outcome.uncleaned = targets
                return outcome
            }
        }
        for target in targets {
            let model = model(for: target)
            let isShownAlone = targets.count == 1 && selection == target
            guard let (url, warning) = await model.publish(asIs: asIs), let context = model.context else {
                if let failure = model.cleanupFailure {
                    outcome.uncleaned.append(target)
                    outcome.problems.append(problem(target, failure))
                } else {
                    outcome.problems.append(problem(target, model.errorMessage ?? "not published"))
                }
                model.cleanupFailure = nil
                model.errorMessage = nil
                continue
            }
            if let pr = published(target, context: context, at: url) {
                outcome.published.append(pr)
                if isShownAlone { selection = pr.target }
            }
            if let warning { outcome.problems.append(targets.count == 1 ? warning : problem(target, title: context.title, warning)) }
        }
        return outcome
    }

    private func problem(_ target: ReviewTarget, title: String? = nil, _ message: String) -> String {
        "\(title ?? store.sidebarItem(target)?.title ?? target.storageKey): \(message)"
    }

    /// A few at a time, each its own `claude`. Returns why any failed, and then keeps no cleanup.
    private func cleanUp(_ targets: [ReviewTarget]) async -> [String] {
        let names = await NamedBranch.load()
        let models = targets.map(model(for:))
        await withTaskGroup(of: Void.self) { group in
            for (index, model) in models.enumerated() {
                if index >= Self.cleanupsAtOnce { await group.next() }
                group.addTask { _ = await model.cleanUp(names: names) }
            }
        }
        var failures: [String] = []
        for model in models {
            if let failure = model.cleanupFailure { failures.append(problem(model.target, failure)) }
            model.cleanupFailure = nil
        }
        if !failures.isEmpty { models.forEach { $0.dropCleanup() } }
        return failures
    }

    private static let cleanupsAtOnce = 4

    /// GitHub refuses a PR whose base branch isn't pushed yet, so a stack goes out from the bottom.
    func basesFirst(_ targets: [ReviewTarget]) -> [ReviewTarget] {
        var remaining = targets
        var result: [ReviewTarget] = []
        while !remaining.isEmpty {
            let next = remaining.firstIndex { target in !remaining.contains { isStacked(target, on: $0) } } ?? 0
            result.append(remaining.remove(at: next))
        }
        return result
    }

    private func isStacked(_ target: ReviewTarget, on base: ReviewTarget) -> Bool {
        guard target != base, case .trial(let id) = target, case .trial(let baseId) = base,
              let trial = store.trial(id), let below = store.trial(baseId) else { return false }
        return trial.repoPath == below.repoPath && Publishing.baseBranch(trial.baseRef) == below.branch
    }

    func inSidebarOrder(_ targets: [ReviewTarget]) -> [ReviewTarget] {
        let order = sidebarOrder
        return targets.sorted { (order.firstIndex(of: $0) ?? .max) < (order.firstIndex(of: $1) ?? .max) }
    }

    /// GitHub requests CODEOWNERS and auto-assigned teams a moment after a PR opens, after the first fetch saw none.
    func refetchAfterPublish(_ target: ReviewTarget) async {
        for delay in [3, 10] {
            try? await Task.sleep(for: .seconds(delay))
            guard let model = models[target], let ref = model.pullRequestRef else { return }
            await model.conversation.load(ref)
        }
    }

    /// Steps through the reviews, or through the inbox and opening each thread when one is selected.
    func selectReview(offset: Int) {
        let selected = selectedInboxIDs
        if selected.count == 1 {
            let order = inboxRowOrder(store.inboxList, selected: Set(selected))
            guard let index = order.firstIndex(of: selected[0]) else { return }
            let next = order[min(max(index + offset, 0), order.count - 1)]
            if next != selected[0] { openInbox(next) }
            return
        }
        let list = sidebarOrder
        guard !list.isEmpty else { return }
        guard let selection, let index = list.firstIndex(of: selection) else {
            self.selection = offset > 0 ? list.first : list.last
            return
        }
        self.selection = list[min(max(index + offset, 0), list.count - 1)]
    }

    /// Loads the diffs either side of the selected one ahead of time, so stepping through the sidebar never waits.
    func prefetchNeighbors() {
        let list = sidebarOrder
        guard let selection, let index = list.firstIndex(of: selection) else { return }
        for neighbour in [index + 1, index - 1] where list.indices.contains(neighbour) {
            used(list[neighbour])
            let model = self.model(for: list[neighbour])
            if model.diff == nil, model.errorMessage == nil {
                Task { await GitHubWork.$purpose.withValue(.prefetch) { await model.loadOrRefresh() } }
            }
        }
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
