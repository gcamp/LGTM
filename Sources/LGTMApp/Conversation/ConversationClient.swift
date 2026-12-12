import Foundation

/// Fetches a PR's timeline, review threads and checks with one GraphQL query through `gh`, read-only.
enum ConversationClient {
    static let hunkLines = 4

    private static let actorFields = "login __typename avatarUrl(size: 48)"
    private static let reviewerFields = """
        __typename ... on User { login avatarUrl(size: 48) } ... on Team { name combinedSlug } ... on Bot { login } \
        ... on Mannequin { login }
        """

    static let query = """
        query($owner: String!, $name: String!, $number: Int!) {
          viewer { login }
          repository(owner: $owner, name: $name) {
            pullRequest(number: $number) {
              url updatedAt state isDraft mergeable mergeStateStatus reviewDecision author { \(actorFields) }
              labels(first: 20) { nodes { name color } }
              reviewRequests(first: 20) { nodes { requestedReviewer { \(reviewerFields) } } }
              latestReviews(first: 30) { nodes { author { \(actorFields) } state } }
              commits(last: 1) { nodes { commit { statusCheckRollup { state contexts(first: 50) { nodes {
                __typename
                ... on CheckRun { name status conclusion detailsUrl checkSuite { workflowRun { workflow { name } } } }
                ... on StatusContext { context state targetUrl }
              } } } } } }
              reviewThreads(first: 100) { nodes {
                id isResolved isOutdated path line originalLine
                comments(first: 50) { nodes {
                  id author { \(actorFields) } body createdAt url diffHunk pullRequestReview { id }
                } }
              } }
              timelineItems(last: 100, itemTypes: [ISSUE_COMMENT, PULL_REQUEST_REVIEW, PULL_REQUEST_COMMIT,
                REVIEW_REQUESTED_EVENT, READY_FOR_REVIEW_EVENT, CONVERT_TO_DRAFT_EVENT, MERGED_EVENT, CLOSED_EVENT,
                REOPENED_EVENT, HEAD_REF_FORCE_PUSHED_EVENT, LABELED_EVENT]) {
                nodes {
                  __typename
                  ... on IssueComment { id author { \(actorFields) } body createdAt url }
                  ... on PullRequestReview { id author { \(actorFields) } body state submittedAt createdAt url }
                  ... on PullRequestCommit { id url commit { abbreviatedOid messageHeadline committedDate
                    author { user { \(actorFields) } name } } }
                  ... on ReviewRequestedEvent { id createdAt actor { \(actorFields) } requestedReviewer { \(reviewerFields) } }
                  ... on ReadyForReviewEvent { id createdAt actor { \(actorFields) } url }
                  ... on ConvertToDraftEvent { id createdAt actor { \(actorFields) } url }
                  ... on MergedEvent { id createdAt actor { \(actorFields) } url commit { abbreviatedOid } }
                  ... on ClosedEvent { id createdAt actor { \(actorFields) } url }
                  ... on ReopenedEvent { id createdAt actor { \(actorFields) } }
                  ... on HeadRefForcePushedEvent { id createdAt actor { \(actorFields) }
                    beforeCommit { abbreviatedOid } afterCommit { abbreviatedOid } }
                  ... on LabeledEvent { id createdAt actor { \(actorFields) } label { name color } }
                }
              }
            }
          }
        }
        """

    @concurrent static func fetch(_ ref: PullRequestRef) async throws -> PRConversation {
        let parts = ref.repo.split(separator: "/").map(String.init)
        guard parts.count == 2 else { throw GitHubError.graphQL("bad repo \(ref.repo)") }
        let output = try await Shell.run([
            "gh", "api", "graphql", "-f", "query=\(query)", "-F", "owner=\(parts[0])", "-F", "name=\(parts[1])",
            "-F", "number=\(ref.number)",
        ])
        return try parse(Data(output.utf8))
    }

    static func parse(_ data: Data) throws -> PRConversation {
        let response = try StateCoding.decoder().decode(ConversationResponse.self, from: data)
        if let message = response.errors?.first?.message { throw GitHubError.graphQL(message) }
        guard let pr = response.data?.repository?.pullRequest else { throw GitHubError.graphQL("no such pull request") }
        var conversation = PRConversation(
            url: pr.url, updatedAt: pr.updatedAt, viewer: response.data?.viewer?.login ?? "", state: pr.state,
            isDraft: pr.isDraft, mergeable: pr.mergeable, mergeStateStatus: pr.mergeStateStatus,
            reviewDecision: pr.reviewDecision)
        conversation.author = pr.author?.actor
        conversation.labels = pr.labels.nodes.map { PRLabel(name: $0.name, color: $0.color) }
        conversation.reviewers = reviewers(pr)
        let rollup = pr.commits.nodes.first?.commit.statusCheckRollup
        conversation.checksState = rollup?.state
        conversation.checks = (rollup?.contexts.nodes ?? []).compactMap(\.entry).sorted { $0.state < $1.state }
        conversation.unresolvedThreads = pr.reviewThreads.nodes.count { !$0.isResolved }
        conversation.items = TimelineBuilder(pr: pr).items()
        return conversation
    }

    /// Pending review requests first, then each reviewer's latest review; a request outranks an older review.
    private static func reviewers(_ pr: ConversationResponse.PullRequest) -> [ReviewerVerdict] {
        var verdicts: [ReviewerVerdict] = []
        var seen: Set<String> = []
        for request in pr.reviewRequests.nodes {
            guard let reviewer = request.requestedReviewer?.actor, seen.insert(reviewer.login).inserted else { continue }
            verdicts.append(ReviewerVerdict(reviewer: reviewer, verdict: "REQUESTED"))
        }
        for review in pr.latestReviews.nodes where review.state != "PENDING" {
            guard let author = review.author?.actor, seen.insert(author.login).inserted else { continue }
            verdicts.append(ReviewerVerdict(reviewer: author, verdict: review.state))
        }
        return verdicts
    }
}

/// Turns the timeline nodes and review threads into items, newest first.
private struct TimelineBuilder {
    let pr: ConversationResponse.PullRequest

    func items() -> [TimelineItem] {
        let reviewIds = Set(pr.timelineItems.nodes.compactMap { $0.__typename == "PullRequestReview" ? $0.id : nil })
        var byReview: [String: [ConversationThread]] = [:]
        var reviewOrder: [String] = []
        for thread in pr.reviewThreads.nodes {
            for (reviewId, part) in parts(of: thread) {
                if byReview[reviewId] == nil { reviewOrder.append(reviewId) }
                byReview[reviewId, default: []].append(part)
            }
        }
        var items: [TimelineItem] = []
        for node in pr.timelineItems.nodes {
            guard var item = item(for: node) else { continue }
            if item.kind == .commits, let last = items.last, last.kind == .commits {
                items[items.count - 1] = merged(last, item)
                continue
            }
            if item.kind == .review {
                item.threads = byReview[item.id] ?? []
                // An empty "commented" review only carries replies or nothing; GitHub hides it too.
                if item.verdict == "COMMENTED" && item.body.isEmpty && item.threads.isEmpty { continue }
            }
            items.append(item)
        }
        // Replies in older threads come in reviews the timeline omits; each becomes its own item so it surfaces on top.
        for reviewId in reviewOrder where !reviewIds.contains(reviewId) {
            guard let threads = byReview[reviewId], let latest = threads.flatMap(\.comments).max(by: { $0.at < $1.at }) else {
                continue
            }
            items.append(TimelineItem(
                id: "threads-\(reviewId)", kind: .threadComments, at: latest.at, actor: latest.author, url: latest.url,
                threads: threads))
        }
        return Self.newestFirst(items)
    }

    /// Ties keep the timeline's order, later first.
    static func newestFirst(_ items: [TimelineItem]) -> [TimelineItem] {
        items.enumerated().sorted { lhs, rhs in
            lhs.element.at != rhs.element.at ? lhs.element.at > rhs.element.at : lhs.offset > rhs.offset
        }.map(\.element)
    }

    /// The thread split by the review each comment came in; a review that didn't start it gets its first comment as context.
    private func parts(of thread: ConversationResponse.Thread) -> [(String, ConversationThread)] {
        let comments = thread.comments.nodes
        guard let first = comments.first else { return [] }
        let hunk = first.diffHunk.map(Self.hunkTail) ?? []
        var order: [String] = []
        var grouped: [String: [ConversationComment]] = [:]
        for comment in comments {
            let reviewId = comment.pullRequestReview?.id ?? "none"
            if grouped[reviewId] == nil { order.append(reviewId) }
            grouped[reviewId, default: []].append(comment.comment)
        }
        let originId = first.pullRequestReview?.id ?? "none"
        return order.map { reviewId in
            let isOrigin = reviewId == originId
            let part = ConversationThread(
                id: "\(thread.id)-\(reviewId)", path: thread.path, line: thread.line ?? thread.originalLine,
                isResolved: thread.isResolved, isOutdated: thread.isOutdated, hunk: hunk,
                comments: isOrigin ? comments.map(\.comment) : grouped[reviewId] ?? [],
                replyTo: isOrigin ? nil : first.comment)
            return (reviewId, part)
        }
    }

    static func hunkTail(_ hunk: String) -> [String] {
        let lines = hunk.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("@@") }
        return lines.suffix(ConversationClient.hunkLines).map(String.init)
    }

    private func merged(_ earlier: TimelineItem, _ later: TimelineItem) -> TimelineItem {
        var item = earlier
        item.commits = later.commits + earlier.commits
        item.at = max(earlier.at, later.at)
        item.url = later.url
        if item.actor?.login != later.actor?.login { item.actor = nil }
        return item
    }

    private func item(for node: ConversationResponse.Node) -> TimelineItem? {
        guard let id = node.id else { return nil }
        let actor = (node.author ?? node.actor)?.actor
        let at = node.submittedAt ?? node.createdAt
        switch node.__typename {
        case "IssueComment":
            guard let at else { return nil }
            return TimelineItem(id: id, kind: .comment, at: at, actor: actor, url: node.url, body: node.body ?? "")
        case "PullRequestReview":
            guard let at, node.state != "PENDING" else { return nil }
            return TimelineItem(
                id: id, kind: .review, at: at, actor: actor, url: node.url,
                body: (node.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines), verdict: node.state)
        case "PullRequestCommit":
            guard let commit = node.commit, let oid = commit.abbreviatedOid, let date = commit.committedDate else { return nil }
            let entry = CommitEntry(oid: oid, headline: commit.messageHeadline ?? "", url: node.url, at: date)
            let author = commit.author?.user?.actor
            return TimelineItem(id: id, kind: .commits, at: date, actor: author, url: node.url, commits: [entry])
        default:
            return event(node, id: id, actor: actor)
        }
    }

    private func event(_ node: ConversationResponse.Node, id: String, actor: GitHubActor?) -> TimelineItem? {
        guard let at = node.createdAt else { return nil }
        var item = TimelineItem(id: id, kind: .comment, at: at, actor: actor, url: node.url ?? pr.url)
        switch node.__typename {
        case "ReviewRequestedEvent":
            item.kind = .reviewRequested
            item.detail = node.requestedReviewer?.displayName
        case "ReadyForReviewEvent": item.kind = .readyForReview
        case "ConvertToDraftEvent": item.kind = .convertedToDraft
        case "MergedEvent":
            item.kind = .merged
            item.detail = node.commit?.abbreviatedOid
        case "ClosedEvent": item.kind = .closed
        case "ReopenedEvent": item.kind = .reopened
        case "HeadRefForcePushedEvent":
            item.kind = .forcePushed
            item.detail = "\(node.beforeCommit?.abbreviatedOid ?? "?") → \(node.afterCommit?.abbreviatedOid ?? "?")"
        case "LabeledEvent":
            item.kind = .labeled
            item.detail = node.label?.name
            item.color = node.label?.color
        default:
            return nil
        }
        return item
    }
}

struct ConversationResponse: Decodable {
    struct Message: Decodable { var message: String }
    struct Payload: Decodable {
        var viewer: Viewer?
        var repository: Repository?
    }
    struct Viewer: Decodable { var login: String }
    struct Repository: Decodable { var pullRequest: PullRequest? }
    struct Connection<Element: Decodable>: Decodable { var nodes: [Element] }

    struct Actor: Decodable {
        var login: String
        var __typename: String?
        var avatarUrl: String?

        var actor: GitHubActor {
            GitHubActor(login: login, isBot: GitHubActor.isBot(login: login, typename: __typename), avatarURL: avatarUrl)
        }
    }

    /// A user, bot or team asked to review; a team goes by "org/slug", which `gh` also takes to remove it.
    struct Reviewer: Decodable {
        var __typename: String?
        var login: String?
        var name: String?
        var combinedSlug: String?
        var avatarUrl: String?

        var actor: GitHubActor? {
            guard let label = login ?? combinedSlug ?? name else { return nil }
            return GitHubActor(login: label, isBot: GitHubActor.isBot(login: label, typename: __typename), avatarURL: avatarUrl)
        }

        var displayName: String? { login ?? name }
    }

    struct Request: Decodable { var requestedReviewer: Reviewer? }
    struct LatestReview: Decodable {
        var author: Actor?
        var state: String
    }

    struct Context: Decodable {
        struct Suite: Decodable {
            struct Run: Decodable {
                struct Workflow: Decodable { var name: String }
                var workflow: Workflow?
            }
            var workflowRun: Run?
        }
        var __typename: String
        var name: String?
        var status: String?
        var conclusion: String?
        var detailsUrl: String?
        var checkSuite: Suite?
        var context: String?
        var state: String?
        var targetUrl: String?

        var entry: CheckEntry? {
            if __typename == "CheckRun", let name {
                let workflow = checkSuite?.workflowRun?.workflow?.name
                let state = status == "COMPLETED" ? CheckState(conclusion ?? "") : .pending
                return CheckEntry(name: workflow.map { "\($0) / \(name)" } ?? name, state: state, url: detailsUrl)
            }
            guard let context, let state else { return nil }
            return CheckEntry(name: context, state: CheckState(state), url: targetUrl)
        }
    }
    struct Rollup: Decodable {
        var state: String
        var contexts: Connection<Context>
    }
    struct CommitNode: Decodable {
        struct Commit: Decodable { var statusCheckRollup: Rollup? }
        var commit: Commit
    }

    struct Comment: Decodable {
        struct Review: Decodable { var id: String }
        var id: String
        var author: Actor?
        var body: String
        var createdAt: Date
        var url: String?
        var diffHunk: String?
        var pullRequestReview: Review?

        var comment: ConversationComment {
            ConversationComment(
                id: id, author: author?.actor ?? GitHubActor(login: "ghost", isBot: false), body: body, at: createdAt, url: url)
        }
    }
    struct Thread: Decodable {
        var id: String
        var isResolved: Bool
        var isOutdated: Bool
        var path: String
        var line: Int?
        var originalLine: Int?
        var comments: Connection<Comment>
    }

    /// Any timeline item; which fields are set depends on `__typename`.
    struct Node: Decodable {
        struct Commit: Decodable {
            struct Author: Decodable {
                var user: Actor?
                var name: String?
            }
            var abbreviatedOid: String?
            var messageHeadline: String?
            var committedDate: Date?
            var author: Author?
        }
        struct ShortCommit: Decodable { var abbreviatedOid: String }
        struct Label: Decodable {
            var name: String
            var color: String
        }
        var __typename: String
        var id: String?
        var author: Actor?
        var actor: Actor?
        var body: String?
        var state: String?
        var submittedAt: Date?
        var createdAt: Date?
        var url: String?
        var commit: Commit?
        var requestedReviewer: Reviewer?
        var beforeCommit: ShortCommit?
        var afterCommit: ShortCommit?
        var label: Label?
    }

    struct PullRequest: Decodable {
        var url: String
        var updatedAt: Date
        var state: String
        var isDraft: Bool
        var mergeable: String
        var mergeStateStatus: String?
        var reviewDecision: String?
        var author: Actor?
        var labels: Connection<Node.Label>
        var reviewRequests: Connection<Request>
        var latestReviews: Connection<LatestReview>
        var commits: Connection<CommitNode>
        var reviewThreads: Connection<Thread>
        var timelineItems: Connection<Node>
    }

    var data: Payload?
    var errors: [Message]?
}
