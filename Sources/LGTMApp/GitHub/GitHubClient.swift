import Foundation

/// Fetches the user's open PRs across all repos with one paginated GraphQL search through `gh`.
enum GitHubClient {
    static let searchQuery = "is:pr is:open author:@me archived:false sort:updated-desc"
    static let maxResults = 200

    /// GitHub gives up with a 504 after about 10 s, and working out whether 50 PRs can merge comes close.
    private static let graphQL = """
        query($q: String!, $cursor: String) {
          search(query: $q, type: ISSUE, first: 25, after: $cursor) {
            pageInfo { hasNextPage endCursor }
            nodes {
              ... on PullRequest {
                number title url headRefName headRefOid baseRefName isDraft reviewDecision mergeable mergeStateStatus updatedAt
                repository { nameWithOwner viewerPermission }
                author { login }
                comments(last: 20) { nodes { author { login __typename } createdAt } }
                reviews(last: 20) { totalCount nodes { author { login __typename } state submittedAt comments { totalCount } } }
                reviewRequests { totalCount }
                latestReviews(first: 20) { nodes { author { login __typename } } }
                reviewThreads { totalCount }
                latestOpinionatedReviews(first: 20) { nodes { state submittedAt } }
                commits(last: 1) { nodes { commit { committedDate statusCheckRollup { state } } } }
                \(PullRequestStack.fields)
              }
            }
          }
        }
        """

    static func fetchOpenPRs() async throws -> [RemotePR] {
        var prs: [RemotePR] = []
        var seen: Set<RemotePR.ID> = []
        var cursor: String?
        repeat {
            let variables: GraphQL.Variables = if let cursor { ["q": searchQuery, "cursor": cursor] } else { ["q": searchQuery] }
            guard let search = try await GraphQL.query(OpenPRsResponse.Payload.self, graphQL, variables)?.search else {
                throw GitHubError.graphQL("empty response")
            }
            // Search pages shift when a PR is opened mid-fetch, so one can come back on two pages.
            prs += search.nodes.compactMap(\.remotePR).filter { seen.insert($0.id).inserted }
            ReviewThreadCounts.note(Dictionary(search.nodes.compactMap(\.reviewThreadCount), uniquingKeysWith: max))
            cursor = search.pageInfo.hasNextPage ? search.pageInfo.endCursor : nil
        } while cursor != nil && prs.count < maxResults
        return prs
    }

    /// `blockedBelow`: a PR below it in its stack can't merge, so neither can it.
    static func classify(isDraft: Bool, reviewDecision: String?, checks: String?, blockedBelow: Bool = false) -> PRSection {
        if isDraft { return .draft }
        if checksFailed(checks) { return .ciFailing }
        if reviewDecision == "CHANGES_REQUESTED" { return .changesRequested }
        if reviewDecision == "APPROVED" && checksPassed(checks) && !blockedBelow { return .readyToMerge }
        return .awaitingReview
    }

    /// GitHub leaves `reviewDecision` null when the branch requires no review; then the latest opinionated reviews decide.
    static func reviewDecision(_ decision: String?, latestOpinions: [String]) -> String? {
        if let decision { return decision }
        if latestOpinions.contains("CHANGES_REQUESTED") { return "CHANGES_REQUESTED" }
        return latestOpinions.contains("APPROVED") ? "APPROVED" : nil
    }

    /// A review's state, or APPROVAL_RECOMMENDED for an approval by someone without write access, which GitHub doesn't count.
    static func verdict(_ state: String, authorCanPush: Bool?) -> String {
        state == "APPROVED" && authorCanPush == false ? "APPROVAL_RECOMMENDED" : state
    }

    /// Whether a commit's rollup state means a check failed.
    static func checksFailed(_ rollup: String?) -> Bool {
        rollup == "FAILURE" || rollup == "ERROR"
    }

    /// Every check passed, or the commit has none; false while some still run.
    static func checksPassed(_ rollup: String?) -> Bool {
        rollup == nil || rollup == "SUCCESS"
    }
}

enum GitHubError: Error, CustomStringConvertible {
    case graphQL(String)
    var description: String {
        switch self {
        case .graphQL(let message): "GitHub: \(message)"
        }
    }
}

private enum OpenPRsResponse {
    struct Payload: Decodable { var search: Search }
    struct Search: Decodable {
        struct PageInfo: Decodable {
            var hasNextPage: Bool
            var endCursor: String?
        }
        var pageInfo: PageInfo
        var nodes: [Node]
    }
}

/// A search hit; every field is optional because non-PR hits decode as empty objects.
private struct Node: Decodable {
    struct Repository: Decodable {
        var nameWithOwner: String
        var viewerPermission: String?
    }
    struct Commits: Decodable {
        struct Entry: Decodable { var commit: Commit }
        struct Commit: Decodable {
            var committedDate: Date?
            var statusCheckRollup: Rollup?
        }
        struct Rollup: Decodable { var state: String }
        var nodes: [Entry]
    }
    struct Count: Decodable { var totalCount: Int }
    struct Login: Decodable {
        var login: String
        var __typename: String?

        var actor: GitHubActor { GitHubActor(login: login, isBot: GitHubActor.isBot(login: login, typename: __typename)) }
    }
    struct Comments: Decodable {
        struct Comment: Decodable {
            var author: Login?
            var createdAt: Date
        }
        var nodes: [Comment]
    }
    /// Every review, those that only carry thread replies among them.
    struct AllReviews: Decodable {
        struct Review: Decodable {
            var author: Login?
            var state: String
            var submittedAt: Date?   // nil while pending
            var comments: Count
        }
        var totalCount: Int
        var nodes: [Review]
    }
    struct LatestReviews: Decodable {
        struct Review: Decodable { var author: Login? }
        var nodes: [Review]
    }
    struct Reviews: Decodable {
        struct Review: Decodable {
            var state: String
            var submittedAt: Date?
        }
        var nodes: [Review]
    }
    var number: Int?
    var title: String?
    var url: URL?
    var headRefName: String?
    var headRefOid: String?
    var baseRefName: String?
    var isDraft: Bool?
    var reviewDecision: String?
    var mergeable: String?
    var mergeStateStatus: String?
    var updatedAt: Date?
    var repository: Repository?
    var commits: Commits?
    var latestOpinionatedReviews: Reviews?
    var author: Login?
    var comments: Comments?
    var reviews: AllReviews?
    var reviewRequests: Count?
    var latestReviews: LatestReviews?
    var reviewThreads: Count?
    var stack: PullRequestStack.Response?

    var reviewThreadCount: (PullRequestRef, Int)? {
        guard let number, let repository, let count = reviewThreads?.totalCount else { return nil }
        return (PullRequestRef(repo: repository.nameWithOwner, number: number), count)
    }

    /// Newest outstanding changes-requested review; a reviewer's later approval replaces theirs.
    var changesRequestedAt: Date? {
        latestOpinionatedReviews?.nodes.filter { $0.state == "CHANGES_REQUESTED" }.compactMap(\.submittedAt).max()
    }

    var feedback: PRFeedback? {
        let comments = (comments?.nodes ?? []).compactMap { comment in
            comment.author.map { PRFeedback.Remark(actor: $0.actor, at: comment.createdAt) }
        }
        let reviews = (reviews?.nodes ?? []).compactMap { review -> PRFeedback.Remark? in
            guard let author = review.author, let at = review.submittedAt else { return nil }
            return PRFeedback.Remark(
                actor: author.actor, at: at, isBareApproval: review.state == "APPROVED" && review.comments.totalCount == 0)
        }
        return PRFeedback.unanswered(
            in: comments + reviews, author: author?.login, lastCommit: commits?.nodes.first?.commit.committedDate)
    }

    /// No pending request and no review from anyone but the author or a bot, so nobody is set to review it. False when
    /// the user can't ask anyone, as on a PR to someone else's repo.
    var hasNoReviewers: Bool {
        guard ViewerAbilities.canRequestReviewers(repository?.viewerPermission), let reviewRequests, let latestReviews else { return false }
        return reviewRequests.totalCount == 0 && latestReviews.nodes.allSatisfy {
            guard let reviewer = $0.author else { return true }
            return GitHubActor.isBot(login: reviewer.login, typename: reviewer.__typename) || reviewer.login == author?.login
        }
    }

    var remotePR: RemotePR? {
        guard let number, let title, let url, let headRefName, let repository, let updatedAt else { return nil }
        var pr = RemotePR(
            repo: repository.nameWithOwner, number: number, title: title, url: url, headRef: headRefName,
            isDraft: false, section: .awaitingReview, updatedAt: updatedAt, headOid: headRefOid,
            changesRequestedAt: changesRequestedAt, baseRef: baseRefName,
            hasReviewFeedback: (reviews?.totalCount ?? 0) + (reviewThreads?.totalCount ?? 0) > 0,
            hasNoReviewers: hasNoReviewers)
        pr.feedback = feedback
        let stack = stack?.stack
        pr.stack = stack?.slot(of: number)
        pr.applyStatus(
            isDraft: isDraft ?? false,
            reviewDecision: GitHubClient.reviewDecision(reviewDecision, latestOpinions: latestOpinionatedReviews?.nodes.map(\.state) ?? []),
            checks: commits?.nodes.first?.commit.statusCheckRollup?.state,
            mergeable: mergeable, mergeStateStatus: mergeStateStatus, blockedBelow: stack?.blocked(below: number) ?? [])
        return pr
    }
}
