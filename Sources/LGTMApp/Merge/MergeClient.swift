import Foundation

/// The three ways GitHub merges a PR, in the order its merge button lists them.
enum MergeMethod: String, CaseIterable, Hashable, Sendable {
    case merge, squash, rebase

    /// `viewerDefaultMergeMethod`: MERGE, SQUASH or REBASE.
    init?(graphQL: String?) {
        guard let graphQL, let method = MergeMethod(rawValue: graphQL.lowercased()) else { return nil }
        self = method
    }

    var title: String {
        switch self {
        case .merge: "Create a merge commit"
        case .squash: "Squash and merge"
        case .rebase: "Rebase and merge"
        }
    }

    var ghFlag: String { "--\(rawValue)" }
}

/// What the repo allows when merging, from its settings.
struct RepoMergeSettings: Hashable, Sendable {
    var allowed: [MergeMethod]
    var viewerDefault: MergeMethod?
    var autoMergeAllowed = false
    var deleteBranchOnMerge = false
    var squashTitle: String?        // PR_TITLE or COMMIT_OR_PR_TITLE
    var squashMessage: String?      // PR_BODY, COMMIT_MESSAGES or BLANK

    /// The viewer's last method when the repo still allows it, else the first allowed one.
    var defaultMethod: MergeMethod? {
        if let viewerDefault, allowed.contains(viewerDefault) { return viewerDefault }
        return allowed.first
    }

    /// The squash commit's title, as GitHub would prefill it.
    func squashSubject(title: String, number: Int, onlyCommit: String?) -> String {
        let base = squashTitle == "COMMIT_OR_PR_TITLE" ? onlyCommit ?? title : title
        return "\(base) (#\(number))"
    }

    /// The squash commit's body, or nil when GitHub's own default (the commit messages) should be kept.
    func squashBody(prBody: String) -> String? {
        switch squashMessage {
        case "BLANK": ""
        case "COMMIT_MESSAGES": nil
        default: prBody
        }
    }
}

/// A check as merging sees it; `isRequired` is nil when unknown, e.g. from the conversation's query.
struct MergeCheck: Hashable, Sendable {
    var name: String
    var state: CheckState
    var isRequired: Bool?
}

/// The PR state that decides whether it can merge.
struct MergeStatus: Hashable, Sendable {
    var state = "OPEN"
    var isDraft = false
    var mergeable = "UNKNOWN"           // MERGEABLE, CONFLICTING or UNKNOWN
    var mergeStateStatus: String?       // CLEAN, BLOCKED, BEHIND, UNSTABLE, DIRTY, HAS_HOOKS, UNKNOWN
    var reviewDecision: String?         // nil when the branch requires no review
    var approvals = 0
    var checks: [MergeCheck] = []
    var unresolvedThreads = 0
    var baseRef = "the base branch"
}

extension MergeStatus {
    init(_ conversation: PRConversation, baseRef: String?) {
        self.init(
            state: conversation.state, isDraft: conversation.isDraft, mergeable: conversation.mergeable,
            mergeStateStatus: conversation.mergeStateStatus, reviewDecision: conversation.reviewDecision,
            approvals: conversation.reviewers.count { $0.verdict == "APPROVED" },
            checks: conversation.checks.map { MergeCheck(name: $0.name, state: $0.state, isRequired: nil) },
            unresolvedThreads: conversation.unresolvedThreads, baseRef: baseRef ?? "the base branch")
    }
}

/// One reason not to merge, in plain words. `blocking` ones stop the merge; `autoMergeWaits` ones auto-merge can wait out.
struct MergeBlocker: Hashable, Sendable {
    var message: String
    var blocking: Bool
    var autoMergeWaits = false
}

/// The blockers for a PR's status, blocking ones first.
struct MergeAssessment: Hashable, Sendable {
    var blockers: [MergeBlocker]

    var canMergeNow: Bool { !blockers.contains(where: \.blocking) }

    /// Blocked only by what auto-merge waits for: running required checks or a required review.
    var autoMergeCouldWait: Bool {
        let blocking = blockers.filter(\.blocking)
        return !blocking.isEmpty && blocking.allSatisfy(\.autoMergeWaits)
    }

    init(blockers: [MergeBlocker]) {
        self.blockers = blockers.filter(\.blocking) + blockers.filter { !$0.blocking }
    }

    init(_ status: MergeStatus) {
        self.init(blockers: Self.blockers(status))
    }

    private static func blockers(_ status: MergeStatus) -> [MergeBlocker] {
        if status.state != "OPEN" {
            return [MergeBlocker(message: "It is already \(status.state.lowercased()).", blocking: true)]
        }
        var blockers: [MergeBlocker] = []
        if status.isDraft {
            blockers.append(MergeBlocker(message: "It is a draft. Mark it ready for review first.", blocking: true))
        }
        if status.mergeable == "CONFLICTING" || status.mergeStateStatus == "DIRTY" {
            blockers.append(MergeBlocker(
                message: "It conflicts with \(status.baseRef). Resolve the conflicts first.", blocking: true))
        }
        blockers += checkBlockers(status)
        switch status.reviewDecision {
        case "CHANGES_REQUESTED":
            blockers.append(MergeBlocker(message: "A reviewer requested changes, and the branch requires approval.", blocking: true))
        case "REVIEW_REQUIRED":
            blockers.append(MergeBlocker(
                message: "The branch requires an approval from someone with write access, and none is in yet.", blocking: true, autoMergeWaits: true))
        default:
            if status.approvals == 0 {
                blockers.append(MergeBlocker(message: "No one approved it yet; the branch doesn't require it.", blocking: false))
            }
        }
        if status.unresolvedThreads > 0 {
            let count = status.unresolvedThreads
            blockers.append(MergeBlocker(
                message: count == 1 ? "1 review thread is unresolved." : "\(count) review threads are unresolved.", blocking: false))
        }
        switch status.mergeStateStatus {
        case "BEHIND":
            blockers.append(MergeBlocker(
                message: "\(status.baseRef) has commits this branch lacks, and the branch must be up to date. Update it first.",
                blocking: true))
        case "BLOCKED" where !blockers.contains(where: \.blocking):
            blockers.append(MergeBlocker(
                message: "Branch protection blocks the merge, e.g. a required check, review or resolved conversation.",
                blocking: true))
        case "UNSTABLE" where !status.checks.contains { $0.state == .failed || $0.state == .pending }:
            blockers.append(MergeBlocker(message: "Some checks are not passing; GitHub still allows the merge.", blocking: false))
        case "UNKNOWN":
            blockers.append(MergeBlocker(message: "GitHub is still working out whether it can merge.", blocking: false))
        default:
            break
        }
        return blockers
    }

    /// Without `isRequired`, a BLOCKED PR's failing and running checks are taken as required.
    private static func checkBlockers(_ status: MergeStatus) -> [MergeBlocker] {
        let assumeRequired = status.mergeStateStatus == "BLOCKED"
        var blockers: [MergeBlocker] = []
        for state in [CheckState.failed, .pending] {
            let matching = status.checks.filter { $0.state == state }
            let required = names(matching.filter { $0.isRequired ?? assumeRequired })
            let optional = names(matching.filter { !($0.isRequired ?? assumeRequired) })
            let verb = state == .failed ? "failing" : "still running"
            if !required.isEmpty {
                blockers.append(MergeBlocker(
                    message: "\(count(required, "required check")) \(verb): \(required.joined(separator: ", ")).",
                    blocking: true, autoMergeWaits: state == .pending))
            }
            if !optional.isEmpty {
                blockers.append(MergeBlocker(
                    message: "\(count(optional, "check")) \(verb), not required: \(optional.joined(separator: ", ")).",
                    blocking: false))
            }
        }
        return blockers
    }

    /// The same check reruns per suite; name it once.
    private static func names(_ checks: [MergeCheck]) -> [String] {
        var seen: Set<String> = []
        return checks.map(\.name).filter { seen.insert($0).inserted }
    }

    /// A stack merges all or none, so a PR below this one that can't merge stops it.
    static func stackBlockers(_ stack: PullRequestStack?, below number: Int) -> [MergeBlocker] {
        (stack?.blocked(below: number) ?? []).compactMap { entry in
            entry.blocker.map { MergeBlocker(message: "#\(entry.number) below it \($0.reason)", blocking: true) }
        }
    }

    private static func count(_ names: [String], _ noun: String) -> String {
        names.count == 1 ? "1 \(noun)" : "\(names.count) \(noun)s"
    }
}

private extension PullRequestStack.Blocker {
    /// What follows "#12 below it".
    var reason: String {
        switch self {
        case .closed: "is closed, so the stack can't merge past it."
        case .draft: "is a draft, and merging merges it too. Mark it ready first."
        case .conflicts: "has conflicts, and merging merges it too. Resolve them first."
        case .changesRequested: "has changes requested, and merging merges it too."
        case .approvalRequired: "still needs an approval, and merging merges it too."
        case .behind: "must be brought up to date with its base first."
        case .protected: "is blocked by branch protection, e.g. a required check, review or resolved conversation."
        }
    }
}

/// Everything the merge sheet shows: the repo's settings and the PR's merge state.
struct MergeInfo: Hashable, Sendable {
    var repo: String
    var number: Int
    var title: String
    var body: String
    var url: URL?
    var headRef: String
    var headOid: String
    var settings: RepoMergeSettings
    var status: MergeStatus
    var viewerCanEnableAutoMerge = false
    var autoMergeEnabled = false
    /// The headline of the PR's only commit, which COMMIT_OR_PR_TITLE squashes use.
    var onlyCommit: String?
    var stack: PullRequestStack?

    /// What merging takes along: the open PRs below this one in its stack, which GitHub merges with it, all or none.
    var stackBelow: [PullRequestStack.Entry] { stack?.openBelow(number) ?? [] }

    /// With open PRs below it, its base is the next PR's branch, so only GitHub's stack merge lands it in the stack's base.
    var mergesStack: Bool { !stackBelow.isEmpty }

    /// Where the merge lands.
    var mergeBase: String { mergesStack ? stack?.base ?? status.baseRef : status.baseRef }

    var assessment: MergeAssessment {
        MergeAssessment(blockers: MergeAssessment.stackBlockers(stack, below: number) + MergeAssessment(status).blockers)
    }

    /// Auto-merge would land the PR in the branch below it.
    var offersAutoMerge: Bool {
        settings.autoMergeAllowed && viewerCanEnableAutoMerge && !autoMergeEnabled && !mergesStack
            && assessment.autoMergeCouldWait
    }
}

/// Reads a repo's merge settings and a PR's merge state with one GraphQL query, read-only.
enum MergeClient {
    static let query = """
        query($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) {
            mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed autoMergeAllowed deleteBranchOnMerge
            viewerDefaultMergeMethod squashMergeCommitTitle squashMergeCommitMessage
            pullRequest(number: $number) {
              title body url state isDraft mergeable mergeStateStatus reviewDecision headRefName headRefOid baseRefName
              viewerCanEnableAutoMerge autoMergeRequest { enabledAt } \(PullRequestStack.fields)
              latestReviews(first: 30) { nodes { state authorCanPushToRepository } }
              reviewThreads(first: 100) { nodes { isResolved } }
              commits(last: 1) { totalCount nodes { commit { messageHeadline statusCheckRollup { contexts(first: 100) { nodes {
                __typename
                ... on CheckRun { name status conclusion isRequired(pullRequestNumber: $number) }
                ... on StatusContext { context state isRequired(pullRequestNumber: $number) }
              } } } } } }
            }
          }
        }
        """

    @concurrent static func fetch(repo: String, number: Int) async throws -> MergeInfo {
        try parse(await GraphQL.pullRequest(query, repo: repo, number: number), repo: repo, number: number)
    }

    static func parse(_ data: Data, repo: String, number: Int) throws -> MergeInfo {
        guard let repository = try GraphQL.decode(MergeResponse.Payload.self, from: data)?.repository,
              let pr = repository.pullRequest
        else {
            throw GitHubError.graphQL("no such pull request")
        }
        var allowed: [MergeMethod] = []
        if repository.mergeCommitAllowed { allowed.append(.merge) }
        if repository.squashMergeAllowed { allowed.append(.squash) }
        if repository.rebaseMergeAllowed { allowed.append(.rebase) }
        let settings = RepoMergeSettings(
            allowed: allowed, viewerDefault: MergeMethod(graphQL: repository.viewerDefaultMergeMethod),
            autoMergeAllowed: repository.autoMergeAllowed ?? false, deleteBranchOnMerge: repository.deleteBranchOnMerge,
            squashTitle: repository.squashMergeCommitTitle, squashMessage: repository.squashMergeCommitMessage)
        let commit = pr.commits.nodes.first?.commit
        let status = MergeStatus(
            state: pr.state, isDraft: pr.isDraft, mergeable: pr.mergeable, mergeStateStatus: pr.mergeStateStatus,
            reviewDecision: pr.reviewDecision, approvals: pr.latestReviews.nodes.count { $0.verdict == "APPROVED" },
            checks: (commit?.statusCheckRollup?.contexts.nodes ?? []).compactMap(\.mergeCheck),
            unresolvedThreads: pr.reviewThreads.nodes.count { !$0.isResolved }, baseRef: pr.baseRefName)
        return MergeInfo(
            repo: repo, number: number, title: pr.title, body: pr.body, url: URL(string: pr.url), headRef: pr.headRefName,
            headOid: pr.headRefOid, settings: settings, status: status,
            viewerCanEnableAutoMerge: pr.viewerCanEnableAutoMerge, autoMergeEnabled: pr.autoMergeRequest != nil,
            onlyCommit: pr.commits.totalCount == 1 ? commit?.messageHeadline : nil, stack: pr.stack?.stack)
    }
}

private enum MergeResponse {
    struct Payload: Decodable { var repository: Repository? }
    struct Repository: Decodable {
        var mergeCommitAllowed: Bool
        var squashMergeAllowed: Bool
        var rebaseMergeAllowed: Bool
        var autoMergeAllowed: Bool?
        var deleteBranchOnMerge: Bool
        var viewerDefaultMergeMethod: String?
        var squashMergeCommitTitle: String?
        var squashMergeCommitMessage: String?
        var pullRequest: PullRequest?
    }
    struct Review: Decodable {
        var state: String
        var authorCanPushToRepository: Bool?
        var verdict: String { GitHubClient.verdict(state, authorCanPush: authorCanPushToRepository) }
    }
    struct Thread: Decodable { var isResolved: Bool }
    struct AutoMerge: Decodable { var enabledAt: String? }
    struct Rollup: Decodable { var contexts: Connection<StatusCheckContext> }
    struct Commits: Decodable {
        struct Node: Decodable { var commit: Commit }
        struct Commit: Decodable {
            var messageHeadline: String
            var statusCheckRollup: Rollup?
        }
        var totalCount: Int
        var nodes: [Node]
    }
    struct PullRequest: Decodable {
        var title: String
        var body: String
        var url: String
        var state: String
        var isDraft: Bool
        var mergeable: String
        var mergeStateStatus: String?
        var reviewDecision: String?
        var headRefName: String
        var headRefOid: String
        var baseRefName: String
        var viewerCanEnableAutoMerge: Bool
        var autoMergeRequest: AutoMerge?
        var latestReviews: Connection<Review>
        var reviewThreads: Connection<Thread>
        var commits: Commits
        var stack: PullRequestStack.Response?
    }
}
