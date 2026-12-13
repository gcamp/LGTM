import Foundation
import Observation

/// Single source of truth the menu and windows observe.
@MainActor
@Observable
final class AppStore {
    var localTrials: [LocalTrial] = [] { didSet { groupingCache = nil } }
    var remotePRs: [RemotePR] = [] { didSet { groupingCache = nil } }
    /// GitHub notification threads, read and unread, newest first.
    var inbox: [InboxItem] = []
    var projects: [Project] = [] { didSet { groupingCache = nil } }
    var sessionIndex = SessionIndex() { didSet { groupingCache = nil } }
    var showsArchivedProjects = false { didSet { groupingCache = nil } }
    var lastError: String?
    /// Snoozed PRs and trials by `ReviewTarget.snoozeKey`, and the snooze sheet the window shows.
    var snoozes: [String: SnoozeRecord]
    var snoozePrompt: SnoozePrompt?
    /// The PR the merge sheet is open for, and those merged this session, kept out until search catches up.
    var mergePrompt: MergePrompt?
    var mergedPRs: Set<RemotePR.ID> = []
    /// `sidebar` as last computed; every view update asked for it several times.
    @ObservationIgnored private var groupingCache: SidebarGrouping?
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

    /// The project holding a review, archived ones included.
    /// The open PR behind `target`, as last polled.
    func listedPR(_ target: ReviewTarget) -> RemotePR? {
        guard case .pullRequest(let repo, let number) = target else { return nil }
        return remotePRs.first { $0.repo == repo && $0.number == number }
    }

    func project(for target: ReviewTarget) -> Project? {
        switch target {
        case .trial(let id):
            return localTrials.first { $0.id == id }.flatMap { ProjectMembership.project(for: $0, in: projects) }
        case .pullRequest(let repo, let number):
            let key = Project.pullRequestKey(repo: repo, number: number)
            let pr = remotePRs.first { $0.draftKey == key }
            return ProjectMembership.project(forPullRequest: key, creator: pr.flatMap(sessionIndex.creator), in: projects)
        }
    }

    /// Everything under "To review", PRs that need the user (CI failing, changes requested, ready to merge)
    /// and, when the setting is on, unread GitHub notifications. Snoozed items don't count.
    func attentionCount(countingInbox: Bool) -> Int {
        let trials = localTrials.filter { !isSnoozed(.trial($0.id)) }.count
        let drafts = draftsToReview.filter { !isSnoozed($0.target) }.count
        let reviews = trials + drafts + remotePRs.filter { $0.needsAttention && !isSnoozed($0.target) }.count
        return reviews + (countingInbox ? unreadInbox.count : 0)
    }

    var unreadInbox: [InboxItem] { inbox.filter(\.unread) }

    func inboxItems(_ ids: some Sequence<InboxItem.ID>) -> [InboxItem] {
        let ids = Set(ids)
        return inbox.filter { ids.contains($0.id) }
    }
}
