import Foundation

/// Fetches a PR's timeline, review threads and checks, or an issue's comments, with one GraphQL query through `gh`, read-only.
enum ConversationClient {
    static let hunkLines = 4

    private static let actorFields = "login __typename avatarUrl(size: 48)"
    private static let reactionFields = "reactionGroups { content viewerHasReacted reactors(first: 10) { totalCount nodes { ... on Actor { login } } } }"
    private static let commentAbilities = "viewerCanUpdate viewerCanDelete viewerCanReact \(reactionFields)"
    private static let subjectFields = """
        id locked viewerCanUpdate viewerCanReact viewerCanClose viewerCanReopen viewerCanLabel viewerCanAssign viewerDidAuthor \
        \(reactionFields) assignees(first: 10) { nodes { id login avatarUrl(size: 48) } } \
        labels(first: 20) { nodes { id name color description } }
        """
    private static let reviewerFields = """
        __typename ... on User { login avatarUrl(size: 48) } ... on Team { name combinedSlug } ... on Bot { login } \
        ... on Mannequin { login }
        """

    static let query = """
        query($owner: String!, $name: String!, $number: Int!, $threads: Int!) {
          viewer { login avatarUrl(size: 48) }
          repository(owner: $owner, name: $name) {
            viewerPermission
            pullRequest(number: $number) {
              url createdAt updatedAt state isDraft mergeable mergeStateStatus reviewDecision author { \(actorFields) }
              title body bodyHTML headRefName baseRefName \(subjectFields) \(PullRequestStack.fields)
              reviewRequests(first: 20) { nodes { requestedReviewer { \(reviewerFields) } } }
              latestReviews(first: 30) { nodes { author { \(actorFields) } state authorCanPushToRepository } }
              latestOpinionatedReviews(first: 30) { nodes { state } }
              commits(last: 1) { nodes { commit { statusCheckRollup { state contexts(first: 50) { nodes {
                __typename
                ... on CheckRun { name status conclusion detailsUrl startedAt completedAt isRequired(pullRequestNumber: $number)
                  checkSuite { app { logoUrl(size: 40) } workflowRun { event workflow { name } } } }
                ... on StatusContext { context state targetUrl description avatarUrl(size: 40) isRequired(pullRequestNumber: $number) }
              } } } } } }
              reviewThreads(first: $threads) { totalCount nodes {
                id isResolved resolvedBy { login } isOutdated path line originalLine startLine originalStartLine viewerCanReply viewerCanResolve viewerCanUnresolve
                comments(first: 50) { nodes {
                  id author { \(actorFields) } body bodyHTML createdAt url diffHunk pullRequestReview { id } \(commentAbilities)
                } }
              } }
              timelineItems(last: 100, itemTypes: [ISSUE_COMMENT, PULL_REQUEST_REVIEW, PULL_REQUEST_COMMIT,
                REVIEW_REQUESTED_EVENT, READY_FOR_REVIEW_EVENT, CONVERT_TO_DRAFT_EVENT, MERGED_EVENT, CLOSED_EVENT,
                REOPENED_EVENT, HEAD_REF_FORCE_PUSHED_EVENT, LABELED_EVENT]) {
                nodes {
                  __typename
                  ... on IssueComment { id author { \(actorFields) } body bodyHTML createdAt url \(commentAbilities) }
                  ... on PullRequestReview { id author { \(actorFields) } body bodyHTML state authorCanPushToRepository submittedAt createdAt url
                    viewerCanUpdate viewerCanReact \(reactionFields) }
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

    static let issueQuery = """
        query($owner: String!, $name: String!, $number: Int!) {
          viewer { login avatarUrl(size: 48) }
          repository(owner: $owner, name: $name) {
            viewerPermission
            issue(number: $number) {
              url createdAt updatedAt state stateReason title body bodyHTML author { \(actorFields) } \(subjectFields)
              timelineItems(last: 100, itemTypes: [ISSUE_COMMENT, CLOSED_EVENT, REOPENED_EVENT, LABELED_EVENT]) {
                nodes {
                  __typename
                  ... on IssueComment { id author { \(actorFields) } body bodyHTML createdAt url \(commentAbilities) }
                  ... on ClosedEvent { id createdAt actor { \(actorFields) } url stateReason }
                  ... on ReopenedEvent { id createdAt actor { \(actorFields) } }
                  ... on LabeledEvent { id createdAt actor { \(actorFields) } label { name color } }
                }
              }
            }
          }
        }
        """

    @concurrent static func fetchIssue(repo: String, number: Int) async throws -> PRConversation {
        try parseIssue(await GraphQL.pullRequest(issueQuery, repo: repo, number: number))
    }

    /// Asks for as many review threads as the PR had, and again for more when a review added some since.
    @concurrent static func fetch(_ ref: PullRequestRef) async throws -> PRConversation {
        var page = ReviewThreadCounts.page(for: ref)
        while true {
            let data = try await GraphQL.run(query, repo: ref.repo, ["number": ref.number, "threads": page])
            let (conversation, threadCount) = try parseCountingThreads(data)
            guard let total = threadCount else { return conversation }
            ReviewThreadCounts.note([ref: total])
            guard total > page, page < ReviewThreadCounts.maxPage else { return conversation }
            page = ReviewThreadCounts.page(for: ref)
        }
    }

    static func parse(_ data: Data) throws -> PRConversation {
        try parseCountingThreads(data).conversation
    }

    /// The conversation, and how many review threads the PR has in all.
    static func parseCountingThreads(_ data: Data) throws -> (conversation: PRConversation, threadCount: Int?) {
        let payload = try GraphQL.decode(ConversationResponse.Payload.self, from: data)
        guard let pr = payload?.repository?.pullRequest else { throw GitHubError.graphQL("no such pull request") }
        var conversation = PRConversation(
            url: pr.url, updatedAt: pr.updatedAt, viewer: payload?.viewer?.login ?? "", state: pr.state,
            isDraft: pr.isDraft, mergeable: pr.mergeable, mergeStateStatus: pr.mergeStateStatus,
            reviewDecision: GitHubClient.reviewDecision(
                pr.reviewDecision, latestOpinions: pr.latestOpinionatedReviews?.nodes.map(\.state) ?? []))
        conversation.title = pr.title ?? ""
        conversation.body = pr.body ?? ""
        conversation.bodyHTML = pr.bodyHTML
        conversation.headRef = pr.headRefName
        conversation.baseRef = pr.baseRefName
        conversation.author = pr.author?.actor
        conversation.createdAt = pr.createdAt
        conversation.stack = pr.stack?.stack
        apply(pr.subject, viewer: payload?.viewer, permission: payload?.repository?.viewerPermission, to: &conversation)
        conversation.can.review = !conversation.viewerDidAuthor && conversation.can.comment && pr.state == "OPEN"
        conversation.reviewers = reviewers(pr.fields)
        let rollup = pr.commits.nodes.first?.commit.statusCheckRollup
        conversation.checksState = rollup?.state
        conversation.checks = (rollup?.contexts.nodes ?? []).compactMap(\.entry).sorted { $0.state < $1.state }
        conversation.unresolvedThreads = pr.reviewThreads.nodes.count { !$0.isResolved }
        conversation.items = TimelineBuilder(url: pr.url, nodes: pr.timelineItems.nodes, threads: pr.reviewThreads.nodes).items()
        return (conversation, pr.reviewThreads.totalCount)
    }

    static func parseIssue(_ data: Data) throws -> PRConversation {
        let payload = try GraphQL.decode(ConversationResponse.IssuePayload.self, from: data)
        guard let issue = payload?.repository?.issue else { throw GitHubError.graphQL("no such issue") }
        var conversation = PRConversation(
            url: issue.url, updatedAt: issue.updatedAt, viewer: payload?.viewer?.login ?? "", state: issue.state, isDraft: false,
            isIssue: true, stateReason: issue.stateReason, title: issue.title, body: issue.body, mergeable: "UNKNOWN")
        conversation.author = issue.author?.actor
        conversation.bodyHTML = issue.bodyHTML
        conversation.createdAt = issue.createdAt
        apply(issue.subject, viewer: payload?.viewer, permission: payload?.repository?.viewerPermission, to: &conversation)
        conversation.items = TimelineBuilder(url: issue.url, nodes: issue.timelineItems.nodes, threads: []).items()
        return conversation
    }

    /// The fields a PR and an issue share: ids, the viewer's abilities, reactions, labels and assignees.
    private static func apply(
        _ subject: ConversationResponse.Subject, viewer: ConversationResponse.Viewer?, permission: String?,
        to conversation: inout PRConversation
    ) {
        let writer = ViewerAbilities.canWrite(permission)
        conversation.id = subject.id ?? ""
        conversation.viewerAvatarURL = viewer?.avatarUrl
        conversation.viewerDidAuthor = subject.viewerDidAuthor ?? false
        conversation.can = ViewerAbilities(
            update: subject.viewerCanUpdate ?? false, react: subject.viewerCanReact ?? false,
            comment: subject.id != nil && (subject.locked == false || writer), close: subject.viewerCanClose ?? false,
            reopen: subject.viewerCanReopen ?? false, label: subject.viewerCanLabel ?? false,
            assign: subject.viewerCanAssign ?? false, merge: writer,
            requestReviewers: ViewerAbilities.canRequestReviewers(permission))
        conversation.reactions = subject.reactionGroups.reactions
        conversation.labels = (subject.labels?.nodes ?? []).map {
            PRLabel(name: $0.name, color: $0.color, id: $0.id, description: $0.description)
        }
        conversation.assignees = (subject.assignees?.nodes ?? []).map {
            GitHubActor(login: $0.login, isBot: false, avatarURL: $0.avatarUrl, id: $0.id)
        }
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
            verdicts.append(ReviewerVerdict(
                reviewer: author, verdict: GitHubClient.verdict(review.state, authorCanPush: review.authorCanPushToRepository)))
        }
        return verdicts
    }
}

enum ConversationResponse {
    struct Payload: Decodable {
        var viewer: Viewer?
        var repository: Repository?
    }
    struct Viewer: Decodable {
        var login: String
        var avatarUrl: String?
    }
    struct Repository: Decodable {
        var viewerPermission: String?
        var pullRequest: WithSubject<PullRequest>?
    }
    struct IssuePayload: Decodable {
        struct Repository: Decodable {
            var viewerPermission: String?
            var issue: WithSubject<Issue>?
        }
        var viewer: Viewer?
        var repository: Repository?
    }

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
    struct ReviewState: Decodable { var state: String }
    struct LatestReview: Decodable {
        var author: Actor?
        var state: String
        var authorCanPushToRepository: Bool?
    }

    struct Rollup: Decodable {
        var state: String
        var contexts: Connection<StatusCheckContext>
    }
    struct CommitNode: Decodable {
        struct Commit: Decodable { var statusCheckRollup: Rollup? }
        var commit: Commit
    }

    struct Reaction: Decodable {
        struct Reactor: Decodable { var login: String? }
        struct Reactors: Decodable { var totalCount: Int; var nodes: [Reactor?]? }
        var content: String
        var viewerHasReacted: Bool
        var reactors: Reactors
    }

    struct Comment: Decodable {
        struct Review: Decodable { var id: String }
        var id: String
        var author: Actor?
        var body: String
        var bodyHTML: String?
        var createdAt: Date
        var url: String?
        var diffHunk: String?
        var pullRequestReview: Review?
        var viewerCanUpdate: Bool?
        var viewerCanDelete: Bool?
        var viewerCanReact: Bool?
        var reactionGroups: [Reaction]?

        var comment: ConversationComment {
            ConversationComment(
                id: id, author: author?.actor ?? GitHubActor(login: "ghost", isBot: false), body: body, at: createdAt, url: url,
                can: CommentAbilities(update: viewerCanUpdate ?? false, delete: viewerCanDelete ?? false, react: viewerCanReact ?? false),
                reactions: reactionGroups.reactions, bodyHTML: bodyHTML)
        }
    }
    struct Thread: Decodable {
        var id: String
        var isResolved: Bool
        var resolvedBy: Viewer?
        var isOutdated: Bool
        var viewerCanReply: Bool?
        var viewerCanResolve: Bool?
        var viewerCanUnresolve: Bool?
        var path: String
        var line: Int?
        var originalLine: Int?
        var startLine: Int?
        var originalStartLine: Int?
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
        var bodyHTML: String?
        var state: String?
        var authorCanPushToRepository: Bool?
        var submittedAt: Date?
        var createdAt: Date?
        var url: String?
        var commit: Commit?
        var requestedReviewer: Reviewer?
        var beforeCommit: ShortCommit?
        var afterCommit: ShortCommit?
        var label: Label?
        var stateReason: String?    // an issue's ClosedEvent: COMPLETED or NOT_PLANNED
        var viewerCanUpdate: Bool?
        var viewerCanDelete: Bool?
        var viewerCanReact: Bool?
        var reactionGroups: [Reaction]?

        var abilities: CommentAbilities {
            CommentAbilities(update: viewerCanUpdate ?? false, delete: viewerCanDelete ?? false, react: viewerCanReact ?? false)
        }
    }

    /// What a PR and an issue share; decoded from the same object as their own fields.
    struct Subject: Decodable {
        struct Label: Decodable {
            var id: String?
            var name: String
            var color: String
            var description: String?
        }
        struct Assignee: Decodable {
            var id: String
            var login: String
            var avatarUrl: String?
        }
        var id: String?
        var locked: Bool?
        var viewerCanUpdate: Bool?
        var viewerCanReact: Bool?
        var viewerCanClose: Bool?
        var viewerCanReopen: Bool?
        var viewerCanLabel: Bool?
        var viewerCanAssign: Bool?
        var viewerDidAuthor: Bool?
        var reactionGroups: [Reaction]?
        var assignees: Connection<Assignee>?
        var labels: Connection<Label>?
    }

    /// A PR or issue with the fields they share, both read from the same object.
    @dynamicMemberLookup
    struct WithSubject<Fields: Decodable>: Decodable {
        var fields: Fields
        var subject: Subject

        init(from decoder: any Decoder) throws {
            fields = try Fields(from: decoder)
            subject = try Subject(from: decoder)
        }

        subscript<Value>(dynamicMember keyPath: KeyPath<Fields, Value>) -> Value { fields[keyPath: keyPath] }
    }

    struct ThreadConnection: Decodable {
        var totalCount: Int?
        var nodes: [Thread]
    }

    struct PullRequest: Decodable {
        var url: String
        var createdAt: Date?
        var updatedAt: Date
        var state: String
        var isDraft: Bool
        var mergeable: String
        var mergeStateStatus: String?
        var reviewDecision: String?
        var author: Actor?
        var title: String?
        var body: String?
        var bodyHTML: String?
        var headRefName: String?
        var baseRefName: String?
        var reviewRequests: Connection<Request>
        var latestReviews: Connection<LatestReview>
        var latestOpinionatedReviews: Connection<ReviewState>?
        var commits: Connection<CommitNode>
        var reviewThreads: ThreadConnection
        var timelineItems: Connection<Node>
        var stack: PullRequestStack.Response?
    }

    struct Issue: Decodable {
        var url: String
        var createdAt: Date?
        var updatedAt: Date
        var state: String
        var stateReason: String?
        var title: String
        var body: String
        var bodyHTML: String?
        var author: Actor?
        var timelineItems: Connection<Node>
    }
}

extension Optional<[ConversationResponse.Reaction]> {
    /// Only the emoji someone used.
    var reactions: [ReactionGroup] {
        (self ?? []).filter { $0.reactors.totalCount > 0 }.map {
            ReactionGroup(content: $0.content, count: $0.reactors.totalCount, viewerHasReacted: $0.viewerHasReacted,
                          reactors: ($0.reactors.nodes ?? []).compactMap { $0?.login })
        }
    }
}
