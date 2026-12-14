import Foundation

/// Fetches the user's open PRs across all repos with one paginated GraphQL search through `gh`.
enum GitHubClient {
    static let searchQuery = "is:pr is:open author:@me archived:false sort:updated-desc"
    static let maxResults = 200

    private static let graphQL = """
        query($q: String!, $cursor: String) {
          search(query: $q, type: ISSUE, first: 50, after: $cursor) {
            pageInfo { hasNextPage endCursor }
            nodes {
              ... on PullRequest {
                number title url headRefName headRefOid baseRefName isDraft reviewDecision mergeable mergeStateStatus updatedAt
                repository { nameWithOwner }
                reviews { totalCount }
                reviewThreads { totalCount }
                latestOpinionatedReviews(first: 20) { nodes { state submittedAt } }
                commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
              }
            }
          }
        }
        """

    static func fetchOpenPRs() async throws -> [RemotePR] {
        var prs: [RemotePR] = []
        var seen: Set<RemotePR.ID> = []
        var cursor: String?
        let decoder = StateCoding.decoder()
        repeat {
            let output = if let cursor {
                try await GraphQL.run(graphQL, ["q": searchQuery, "cursor": cursor])
            } else {
                try await GraphQL.run(graphQL, ["q": searchQuery])
            }
            guard let search = try GraphQLResponse<OpenPRsResponse.Payload>.decode(output, with: decoder).payload()?.search else {
                throw GitHubError.graphQL("empty response")
            }
            // Search pages shift when a PR is opened mid-fetch, so one can come back on two pages.
            prs += search.nodes.compactMap(\.remotePR).filter { seen.insert($0.id).inserted }
            ReviewThreadCounts.note(Dictionary(search.nodes.compactMap(\.reviewThreadCount), uniquingKeysWith: max))
            cursor = search.pageInfo.hasNextPage ? search.pageInfo.endCursor : nil
        } while cursor != nil && prs.count < maxResults
        return prs
    }

    static func classify(isDraft: Bool, reviewDecision: String?, checks: String?) -> PRSection {
        if isDraft { return .draft }
        if checks == "FAILURE" || checks == "ERROR" { return .ciFailing }
        if reviewDecision == "CHANGES_REQUESTED" { return .changesRequested }
        if reviewDecision == "APPROVED" && (checks == nil || checks == "SUCCESS") { return .readyToMerge }
        return .awaitingReview
    }

    /// Turns a gh failure into something actionable in the menu.
    static func describe(_ error: Error) -> String {
        guard let failure = error as? Shell.Failure else { return String(describing: error) }
        if failure.stderr.contains("auth login") { return "gh is not logged in. Run `gh auth login`." }
        if failure.status == 127 { return "gh was not found. Install it with `brew install gh`." }
        return failure.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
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
    struct Repository: Decodable { var nameWithOwner: String }
    struct Commits: Decodable {
        struct Entry: Decodable { var commit: Commit }
        struct Commit: Decodable { var statusCheckRollup: Rollup? }
        struct Rollup: Decodable { var state: String }
        var nodes: [Entry]
    }
    struct Count: Decodable { var totalCount: Int }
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
    var reviews: Count?
    var reviewThreads: Count?

    var reviewThreadCount: (PullRequestRef, Int)? {
        guard let number, let repository, let count = reviewThreads?.totalCount else { return nil }
        return (PullRequestRef(repo: repository.nameWithOwner, number: number), count)
    }

    /// Newest outstanding changes-requested review; a reviewer's later approval replaces theirs.
    var changesRequestedAt: Date? {
        latestOpinionatedReviews?.nodes.filter { $0.state == "CHANGES_REQUESTED" }.compactMap(\.submittedAt).max()
    }

    var remotePR: RemotePR? {
        guard let number, let title, let url, let headRefName, let repository, let updatedAt else { return nil }
        let isDraft = isDraft ?? false
        let checks = commits?.nodes.first?.commit.statusCheckRollup?.state
        return RemotePR(
            repo: repository.nameWithOwner, number: number, title: title, url: url, headRef: headRefName,
            isDraft: isDraft,
            section: GitHubClient.classify(isDraft: isDraft, reviewDecision: reviewDecision, checks: checks),
            updatedAt: updatedAt, hasConflicts: mergeable == "CONFLICTING", headOid: headRefOid,
            changesRequestedAt: changesRequestedAt, baseRef: baseRefName, checksFailed: checks == "FAILURE" || checks == "ERROR",
            isBehind: mergeStateStatus == "BEHIND",
            hasReviewFeedback: (reviews?.totalCount ?? 0) + (reviewThreads?.totalCount ?? 0) > 0)
    }
}
