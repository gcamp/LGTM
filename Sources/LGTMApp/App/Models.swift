import Foundation
// The models and storage the app shares with the `lgtm` CLI and the iPhone app, visible in every file of the app.
@_exported import LGTMCore
@_exported import LGTMSync

enum PRSection: String, Codable, CaseIterable {
    case draft, ciFailing, changesRequested, awaitingReview, readyToMerge

    var title: String {
        switch self {
        case .draft: "Draft on GitHub"
        case .ciFailing: "CI failing"
        case .changesRequested: "Changes requested"
        case .awaitingReview: "Awaiting review"
        case .readyToMerge: "Ready to merge"
        }
    }

    var needsAttention: Bool {
        self == .ciFailing || self == .changesRequested || self == .readyToMerge
    }
}

/// An open PR authored by the user, from GitHub.
struct RemotePR: Codable, Identifiable, Hashable {
    /// `PullRequestRef.key`, the key every store and lookup uses.
    var id: String { ref.key }
    var ref: PullRequestRef { PullRequestRef(repo: repo, number: number) }
    var shortRepo: String { GitHubRepo.shortName(repo) }
    var target: ReviewTarget { .pullRequest(ref) }
    var repo: String            // "owner/name"
    var number: Int
    var title: String
    var url: URL
    var headRef: String
    var isDraft: Bool
    var section: PRSection
    var updatedAt: Date
    var hasConflicts = false
    var headOid: String?
    var changesRequestedAt: Date?   // newest outstanding CHANGES_REQUESTED review
    var handled = false             // user marked the changes-requested review as dealt with
    var feedback: PRFeedback?       // someone's comment or review the user hasn't answered
    var myTurnReason: MyTurnReason? // why an awaiting-review PR waits on the user
    var baseRef: String?            // branch the PR merges into
    var checksFailed = false        // also set on drafts, whose section hides CI
    var isBehind = false            // the base has commits the branch lacks
    var hasReviewFeedback = false   // any review or review thread
    var hasNoReviewers = false      // no request pending, no review but the author's, and the user can ask for one
    var stack: StackSlot?
    var status: PRStatus?           // nil until GitHub reported it

    var myTurn: Bool { myTurnReason != nil }
    var needsAttention: Bool { (section.needsAttention && !handled) || myTurn }
    /// The section, or for an approved PR the PRs below it that hold it back.
    var statusTitle: String {
        guard section == .awaitingReview, let status, status.reviewDecision == "APPROVED", let blockers = status.blockedBelow
        else { return section.title }
        return PullRequestStack.blockedLabel(blockers)
    }
    /// What Smart Deploy takes: approved, checks passed, no conflicts, nor a PR below it that isn't.
    var isReadyToDeploy: Bool { section == .readyToMerge && !hasConflicts }
    /// Open for review, but nobody was asked to review it, though the user could ask someone.
    var needsReviewer: Bool { hasNoReviewers && !isDraft }
}

/// The state a PR's page shows that can change on GitHub without `updatedAt` moving, or before it does.
struct PRStatus: Codable, Hashable, Sendable {
    var reviewDecision: String?
    var checksState: String?
    var hasConflicts = false
    /// The PRs below it in its stack that GitHub wouldn't merge; nil for none, as copies cached before this was kept.
    var blockedBelow: [Int]?

    init(reviewDecision: String?, checksState: String?, hasConflicts: Bool, blockedBelow: [PullRequestStack.Entry]) {
        self.reviewDecision = reviewDecision
        self.checksState = checksState
        self.hasConflicts = hasConflicts
        self.blockedBelow = blockedBelow.isEmpty ? nil : blockedBelow.map(\.number)
    }
}

/// What a review window shows: a local trial, or a GitHub draft PR reviewed the same way.
enum ReviewTarget: Codable, Hashable {
    case trial(TrialID)
    case pullRequest(PullRequestRef)

    private enum CodingKeys: String, CodingKey { case trial, pullRequest }
    private enum TrialKeys: String, CodingKey { case _0 }

    // Coded as when the PR case held `repo` and `number` itself, the form `quick_action_runs.target` holds.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.pullRequest) {
            self = .pullRequest(try container.decode(PullRequestRef.self, forKey: .pullRequest))
        } else {
            self = .trial(try container.nestedContainer(keyedBy: TrialKeys.self, forKey: .trial).decode(TrialID.self, forKey: ._0))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .trial(let id):
            var trial = container.nestedContainer(keyedBy: TrialKeys.self, forKey: .trial)
            try trial.encode(id, forKey: ._0)
        case .pullRequest(let ref):
            try container.encode(ref, forKey: .pullRequest)
        }
    }
}

/// Something a project groups: a local trial or a GitHub PR, by trial id or `PullRequestRef.key`.
enum ProjectMember: Hashable, Sendable {
    case trial(TrialID)
    case pullRequest(String)

    var key: String {
        switch self {
        case .trial(let id): id
        case .pullRequest(let key): key
        }
    }
}

/// A sidebar row: a local trial or one of the user's open PRs.
enum ProjectItem: Hashable, Identifiable {
    case trial(LocalTrial)
    case pullRequest(RemotePR)

    var id: ReviewTarget { target }

    var target: ReviewTarget {
        switch self {
        case .trial(let trial): .trial(trial.id)
        case .pullRequest(let pr): pr.target
        }
    }

    var pullRequest: RemotePR? {
        guard case .pullRequest(let pr) = self else { return nil }
        return pr
    }

    var member: ProjectMember {
        switch self {
        case .trial(let trial): .trial(trial.id)
        case .pullRequest(let pr): .pullRequest(pr.id)
        }
    }

    var title: String {
        switch self {
        case .trial(let trial): trial.title
        case .pullRequest(let pr): pr.title
        }
    }

    /// The repo without its owner; a trial's is its checkout's folder.
    var repoName: String {
        switch self {
        case .trial(let trial): URL(filePath: trial.repoPath).lastPathComponent
        case .pullRequest(let pr): String(pr.repo.split(separator: "/").last ?? "")
        }
    }

    /// When it last moved: a trial's registration, a PR's last update.
    var date: Date {
        switch self {
        case .trial(let trial): trial.createdAt
        case .pullRequest(let pr): pr.updatedAt
        }
    }

    /// A trial's priority; PRs have none.
    var priority: TrialPriority? {
        guard case .trial(let trial) = self else { return nil }
        return trial.priority
    }

    /// What a saved group may know it by: a trial that mirrors a draft stands for the draft's PR too.
    var groupKeys: [String] {
        guard case .trial(let trial) = self else { return [member.key] }
        return [trial.id] + [trial.draftPullRequest?.key].compactMap(\.self)
    }

    /// Where it sorts by priority: PRs and trials without one come last.
    var priorityRank: Int { priority?.rank ?? TrialPriority.allCases.count }
}

/// A project and the items it holds right now, for the sidebar and the project page.
struct ProjectGroup: Hashable, Identifiable {
    var project: Project
    var items: [ProjectItem]
    /// The groups in the project, holding only items listed here.
    var reviewGroups: [ReviewGroup] = []
    /// Nothing is left in it: no trial or open PR, nor Claude at work. The sidebar marks it, for the user to archive.
    var isDone = false
    var id: ProjectID { project.id }

    var lastActivity: Date { items.map(\.date).max().map { max($0, project.createdAt) } ?? project.createdAt }
    /// Its most urgent item's.
    var priorityRank: Int { items.map(\.priorityRank).min() ?? TrialPriority.allCases.count }
}

/// The sidebar's layout: projects, most recently active first, then the items in none.
struct SidebarGrouping: Hashable {
    var groups: [ProjectGroup] = []
    var loose: [ProjectItem] = []
    /// The groups outside every project, holding only loose items.
    var looseReviewGroups: [ReviewGroup] = []

    /// The projects with nothing left in them. `working` have a thread running, `busySessions` are mid-turn.
    func doneProjects(working: Set<ProjectID>, busySessions: Set<String>) -> Set<ProjectID> {
        Set(groups.filter {
            $0.items.isEmpty && !$0.project.archived && !working.contains($0.id) && busySessions.isDisjoint(with: $0.project.sessionIds)
        }.map(\.id))
    }

    /// Every item, top to bottom.
    var items: [ProjectItem] { groups.flatMap(\.items) + loose }
    var reviewGroups: [ReviewGroup] { groups.flatMap(\.reviewGroups) + looseReviewGroups }

    /// A project's items and groups, or the loose ones when nil.
    func section(of project: ProjectID?) -> (items: [ProjectItem], reviewGroups: [ReviewGroup]) {
        guard let project else { return (loose, looseReviewGroups) }
        return groups.first { $0.id == project }.map { ($0.items, $0.reviewGroups) } ?? ([], [])
    }

    func reviewGroup(_ id: ReviewGroup.ID) -> ReviewGroup? {
        reviewGroups.first { $0.id == id }
    }

    /// `selection` with the reviews of its selected groups, which show as long as the group is selected.
    func withGroupMembers(_ selection: Set<SidebarSelection>) -> Set<SidebarSelection> {
        let selected = reviewGroups.filter { selection.contains(.group($0.id)) }
        guard !selected.isEmpty else { return selection }
        let members = Set(selected.flatMap(\.members))
        return selection.union(items.filter { members.contains($0.member.key) }.map { .review($0.target) })
    }
}

/// Items one session made that are in no project, offered as a project the user can accept or dismiss.
struct ProjectSuggestion: Hashable, Identifiable {
    var sessionId: String
    var name: String
    var members: [ProjectMember]
    var id: String { sessionId }
}
