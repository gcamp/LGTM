import Foundation
import Observation

/// Single source of truth the menu and windows observe.
@MainActor
@Observable
final class AppStore {
    var localTrials: [LocalTrial] = [] {
        didSet {
            groupingCache = nil
            stacksCache = nil
            trialIndexCache = nil
            recordGoneTrials(oldValue)
        }
    }
    var remotePRs: [RemotePR] = [] {
        didSet {
            groupingCache = nil
            stacksCache = nil
            pullRequestIndexCache = nil
            onPullRequestsChanged?()
            let closed = Set(oldValue.map(\.id)).subtracting(remotePRs.map(\.id))
            guard !closed.isEmpty else { return }
            history.record(oldValue.filter { closed.contains($0.id) }.map { HistoryEntry(pullRequest: $0) })
            onPullRequestsClosed?(closed)
        }
    }
    /// GitHub notification threads, read and unread, newest first.
    var inbox: [InboxItem] = [] {
        didSet {
            foldingCache = nil
            onInboxChanged?()
        }
    }
    var projects: [Project] = [] { didSet { groupingCache = nil } }
    /// Every group as saved; `sidebar` holds them as the lists show them.
    var savedGroups: [ReviewGroup] = [] { didSet { groupingCache = nil } }
    var sessionIndex = SessionIndex() { didSet { groupingCache = nil } }
    /// Whether the open PRs, from the launch cache or GitHub, and the sessions that made them were read yet. Until both, a
    /// project may only look empty.
    var hasReadPullRequests = false
    var hasReadSessionIndex = false
    var showsArchivedProjects = false { didSet { groupingCache = nil } }
    var sidebarSort = Preferences.sidebarSort {
        didSet {
            groupingCache = nil
            UserDefaults.standard.set(sidebarSort.rawValue, forKey: Preferences.sidebarSortKey)
        }
    }
    /// Snoozed PRs, trials and projects by `SnoozeSubject.key`, and the snooze sheet the window shows.
    var snoozes: [String: SnoozeRecord]
    var snoozePrompt: SnoozePrompt?
    /// The trials last read, nil before the first read; a snooze on a trial that left unpublished wakes.
    @ObservationIgnored var liveTrialIds: Set<TrialID>?
    /// The PR the merge sheet is open for, and those merged this session, kept out until search catches up.
    var mergePrompt: MergePrompt?
    var mergedPRs: Set<RemotePR.ID> = []
    /// Conversations fetched newer than the PR list, kept over polls until search reports them too.
    @ObservationIgnored var freshConversations: [RemotePR.ID: PRConversation] = [:]
    /// PRs published from LGTM, kept over polls until search reports them ready.
    @ObservationIgnored var publishedPRs: [RemotePR.ID: RemotePR] = [:]
    /// The trial each PR published since launch came from, for the phone to follow.
    var publishedTrials: [ReviewTarget: TrialID] = [:]
    /// `sidebar` as last computed; every view update asked for it several times.
    @ObservationIgnored private var groupingCache: SidebarGrouping? {
        didSet { if groupingCache == nil { (foldingCache, allProjectsCache) = (nil, nil) } }
    }
    /// `allProjects` as last computed; the phone's index asks for it several times.
    @ObservationIgnored private var allProjectsCache: SidebarGrouping?
    @ObservationIgnored private var foldingCache: InboxFolding?
    @ObservationIgnored private var stacksCache: ReviewStacks?
    /// What each trial's checkout says of GitHub, by `LocalTrial.repoPath`; read once, since every stack asks for it.
    @ObservationIgnored private var origins: [String: ReviewStacks.Origin] = [:]
    /// Where each trial and PR is in its list: every sidebar row looks its own up, several times per update.
    @ObservationIgnored private var trialIndexCache: [TrialID: Int]?
    @ObservationIgnored private var pullRequestIndexCache: [PullRequestRef: Int]?
    /// PRs that left the open list, merged or closed, by `PullRequestRef.key`.
    @ObservationIgnored var onPullRequestsClosed: (@MainActor (Set<String>) -> Void)?
    @ObservationIgnored var onPullRequestsChanged: (@MainActor () -> Void)?
    /// Runs before any view sees the new inbox, so the selection can leave a thread in the same update as its row.
    @ObservationIgnored var onInboxChanged: (@MainActor () -> Void)?
    @ObservationIgnored let db: Database
    @ObservationIgnored let tipWatcher = BranchTipWatcher()
    @ObservationIgnored let replyStore: ReplyStore
    @ObservationIgnored let runTracker = BackgroundRunTracker()
    @ObservationIgnored let history: HistoryLog

    init(db: Database = .shared) {
        self.db = db
        snoozes = SnoozedItems.load(in: db)
        replyStore = ReplyStore(db: db)
        history = HistoryLog(db: db)
    }

    /// Trials that left without becoming a PR: one published, or mirroring a draft, has its PR listed by then.
    private func recordGoneTrials(_ previous: [LocalTrial]) {
        let live = Set(localTrials.map(\.id))
        let gone = previous.filter { !live.contains($0.id) }
        guard !gone.isEmpty else { return }
        let branches = Set(remotePRs.map(\.headRef))
        let listed = Set(remotePRs.map(\.ref))
        history.record(gone.filter { trial in
            !branches.contains(trial.branch) && !(trial.draftPullRequest.map(listed.contains) ?? false)
        }.map { HistoryEntry(trial: $0) })
    }

    /// GitHub drafts the user reviews locally, minus those a local trial already mirrors.
    var draftsToReview: [RemotePR] {
        let mirrored = Set(localTrials.compactMap(\.draftPullRequest))
        return remotePRs.filter { $0.section == .draft && !mirrored.contains($0.ref) }
    }

    /// The main window's sidebar: every trial and open PR, grouped by project.
    var sidebar: SidebarGrouping {
        // Reading every input first keeps the views that use the grouping observing them.
        let (projects, trials, pullRequests, index) = (projects, localTrials, remotePRs, sessionIndex)
        let (includeArchived, sort, saved) = (showsArchivedProjects, sidebarSort, savedGroups)
        if let groupingCache { return groupingCache }
        let grouping = ProjectMembership.grouping(
            projects: projects, trials: trials, pullRequests: pullRequests, index: index, includeArchived: includeArchived,
            sort: sort, reviewGroups: saved, stacks: stacks)
        groupingCache = grouping
        return grouping
    }

    /// The sidebar with every archived project, whatever the window shows.
    var allProjects: SidebarGrouping {
        // Reading every input first keeps what uses the grouping observing them.
        let (projects, trials, pullRequests, index, saved) = (projects, localTrials, remotePRs, sessionIndex, savedGroups)
        if let allProjectsCache { return allProjectsCache }
        let grouping = ProjectMembership.grouping(
            projects: projects, trials: trials, pullRequests: pullRequests, index: index, includeArchived: true,
            reviewGroups: saved, stacks: stacks)
        allProjectsCache = grouping
        return grouping
    }

    /// The stacks trials are in, with the PRs published from them.
    var stacks: ReviewStacks {
        // Reading every input first keeps the views that use the stacks observing them.
        let (trials, pullRequests) = (localTrials, remotePRs)
        if let stacksCache { return stacksCache }
        for path in Set(trials.map(\.repoPath)) where origins[path] == nil { origins[path] = ReviewStacks.Origin.read(path) }
        let stacks = ReviewStacks(trials: trials, pullRequests: pullRequests, origins: origins)
        stacksCache = stacks
        return stacks
    }

    /// The open PR behind `target`, as last polled.
    func listedPR(_ target: ReviewTarget) -> RemotePR? {
        guard case .pullRequest(let ref) = target else { return nil }
        let index = pullRequestIndexCache
            ?? Dictionary(remotePRs.enumerated().map { ($1.ref, $0) }, uniquingKeysWith: { first, _ in first })
        pullRequestIndexCache = index
        // Reading the list even for a PR it lacks keeps the views asking observing it.
        let pullRequests = remotePRs
        return index[ref].map { pullRequests[$0] }
    }

    func trial(_ id: TrialID) -> LocalTrial? {
        let index = trialIndexCache ?? Dictionary(localTrials.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        trialIndexCache = index
        let trials = localTrials
        return index[id].map { trials[$0] }
    }

    func trial(_ target: ReviewTarget) -> LocalTrial? {
        guard case .trial(let id) = target else { return nil }
        return trial(id)
    }

    /// The project holding a review, archived ones included.
    func project(for target: ReviewTarget) -> Project? {
        switch target {
        case .trial(let id):
            return trial(id).flatMap(project(for:))
        case .pullRequest(let ref):
            return project(forPullRequest: ref.key)
        }
    }

    func project(forPullRequest key: String) -> Project? {
        let pr = remotePRs.first { $0.id == key }
        return ProjectMembership.project(forPullRequest: key, creator: pr.flatMap(sessionIndex.creator), in: projects)
    }

    func project(for trial: LocalTrial) -> Project? {
        ProjectMembership.project(for: trial, in: projects)
    }

    /// Reviews to do and PRs that need the user, unsnoozed: trials, then drafts, then PRs, each once.
    var attentionTargets: [ReviewTarget] {
        let candidates = localTrials.map { ReviewTarget.trial($0.id) } + draftsToReview.map(\.target)
            + remotePRs.filter(\.needsAttention).map(\.target)
        let snoozed = snoozedProjects
        var seen: Set<ReviewTarget> = []
        return candidates.filter { !isSnoozed($0, projects: snoozed) && seen.insert($0).inserted }
    }

    /// The inbox split between the Inbox section and the sidebar rows of the PRs it is about.
    var inboxFolding: InboxFolding {
        // Reading every input first keeps the views that use it observing them.
        let (inbox, sidebar) = (inbox, sidebar)
        if let foldingCache { return foldingCache }
        let folding = InboxFolding(inbox: inbox, sidebar: sidebar)
        foldingCache = folding
        return folding
    }

    /// The Inbox section: threads about something with no sidebar row of its own.
    var inboxList: [InboxItem] { inboxFolding.unfolded }

    var unreadInbox: [InboxItem] { inboxList.filter(\.unread) }

    /// Threads about the PR a sidebar row stands for, newest first.
    func rowNotifications(_ target: ReviewTarget) -> [InboxItem] { inboxFolding.byRow[target] ?? [] }

    func inboxItems(_ ids: some Sequence<InboxItem.ID>) -> [InboxItem] {
        let ids = Set(ids)
        return inbox.filter { ids.contains($0.id) }
    }
}
