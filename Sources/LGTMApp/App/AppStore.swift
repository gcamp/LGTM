import Foundation
import Observation

/// Single source of truth the menu and windows observe.
@MainActor
@Observable
final class AppStore {
    var localTrials: [LocalTrial] = [] { didSet { groupingCache = nil } }
    var remotePRs: [RemotePR] = [] {
        didSet {
            groupingCache = nil
            let closed = Set(oldValue.map(\.draftKey)).subtracting(remotePRs.map(\.draftKey))
            if !closed.isEmpty { onPullRequestsClosed?(closed) }
        }
    }
    /// GitHub notification threads, read and unread, newest first.
    var inbox: [InboxItem] = [] { didSet { foldingCache = nil } }
    var projects: [Project] = [] { didSet { groupingCache = nil } }
    var sessionIndex = SessionIndex() { didSet { groupingCache = nil } }
    var showsArchivedProjects = false { didSet { groupingCache = nil } }
    /// Snoozed PRs and trials by `ReviewTarget.snoozeKey`, and the snooze sheet the window shows.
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
    /// `sidebar` as last computed; every view update asked for it several times.
    @ObservationIgnored private var groupingCache: SidebarGrouping? { didSet { if groupingCache == nil { foldingCache = nil } } }
    @ObservationIgnored private var foldingCache: InboxFolding?
    /// PRs that left the open list, merged or closed, by "owner/name#n".
    @ObservationIgnored var onPullRequestsClosed: (@MainActor (Set<String>) -> Void)?
    @ObservationIgnored let tipWatcher = BranchTipWatcher()
    @ObservationIgnored let replyStore: ReplyStore
    @ObservationIgnored let runTracker = BackgroundRunTracker()

    init(db: Database = .shared) {
        snoozes = SnoozedItems.load(in: db)
        replyStore = ReplyStore(db: db)
    }

    /// GitHub drafts the user reviews locally, minus those a local trial already mirrors.
    var draftsToReview: [RemotePR] {
        let mirrored = Set(localTrials.compactMap(\.draftKey))
        return remotePRs.filter { $0.section == .draft && !mirrored.contains($0.draftKey) }
    }

    /// The main window's sidebar: every trial and open PR, grouped by project.
    var sidebar: SidebarGrouping {
        // Reading every input first keeps the views that use the grouping observing them.
        let (projects, trials, pullRequests, index, includeArchived) = (projects, localTrials, remotePRs, sessionIndex, showsArchivedProjects)
        if let groupingCache { return groupingCache }
        let grouping = ProjectMembership.grouping(
            projects: projects, trials: trials, pullRequests: pullRequests, index: index, includeArchived: includeArchived)
        groupingCache = grouping
        return grouping
    }

    /// The open PR behind `target`, as last polled.
    func listedPR(_ target: ReviewTarget) -> RemotePR? {
        guard case .pullRequest(let repo, let number) = target else { return nil }
        return remotePRs.first { $0.repo == repo && $0.number == number }
    }

    /// The project holding a review, archived ones included.
    func project(for target: ReviewTarget) -> Project? {
        switch target {
        case .trial(let id):
            return localTrials.first { $0.id == id }.flatMap(project(for:))
        case .pullRequest(let repo, let number):
            return project(forPullRequest: Project.pullRequestKey(repo: repo, number: number))
        }
    }

    func project(forPullRequest key: String) -> Project? {
        let pr = remotePRs.first { $0.draftKey == key }
        return ProjectMembership.project(forPullRequest: key, creator: pr.flatMap(sessionIndex.creator), in: projects)
    }

    func project(for trial: LocalTrial) -> Project? {
        ProjectMembership.project(for: trial, in: projects)
    }

    /// Reviews to do and PRs that need the user, unsnoozed: trials, then drafts, then PRs, each once.
    var attentionTargets: [ReviewTarget] {
        let candidates = localTrials.map { ReviewTarget.trial($0.id) } + draftsToReview.map(\.target)
            + remotePRs.filter(\.needsAttention).map(\.target)
        var seen: Set<ReviewTarget> = []
        return candidates.filter { !isSnoozed($0) && seen.insert($0).inserted }
    }

    /// The attention targets plus, when `countingInbox`, unread notifications, once per row. Snoozed items don't count.
    func attentionCount(countingInbox: Bool) -> Int {
        let reviews = Set(attentionTargets)
        guard countingInbox else { return reviews.count }
        let notifiedRows = inboxFolding.unreadRows.filter { !isSnoozed($0) && !reviews.contains($0) }
        return reviews.count + unreadInbox.count + notifiedRows.count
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
