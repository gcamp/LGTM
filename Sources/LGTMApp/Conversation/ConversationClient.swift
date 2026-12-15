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
              title body bodyHTML headRefName baseRefName \(subjectFields)
              reviewRequests(first: 20) { nodes { requestedReviewer { \(reviewerFields) } } }
              latestReviews(first: 30) { nodes { author { \(actorFields) } state } }
              commits(last: 1) { nodes { commit { statusCheckRollup { state contexts(first: 50) { nodes {
                __typename
                ... on CheckRun { name status conclusion detailsUrl checkSuite { workflowRun { workflow { name } } } }
                ... on StatusContext { context state targetUrl }
              } } } } } }
              reviewThreads(first: $threads) { totalCount nodes {
                id isResolved isOutdated path line originalLine startLine originalStartLine viewerCanReply viewerCanResolve viewerCanUnresolve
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
                  ... on PullRequestReview { id author { \(actorFields) } body bodyHTML state submittedAt createdAt url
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
        guard let (owner, name) = GitHubRepo.split(ref.repo) else { throw GitHubError.graphQL("bad repo \(ref.repo)") }
        var page = ReviewThreadCounts.page(for: ref)
        while true {
            let data = try await GraphQL.run(query, ["owner": owner, "name": name, "number": ref.number, "threads": page])
            let conversation = try parse(data)
            guard let total = reviewThreadCount(in: data) else { return conversation }
            ReviewThreadCounts.note([ref: total])
            guard total > page, page < ReviewThreadCounts.maxPage else { return conversation }
            page = ReviewThreadCounts.page(for: ref)
        }
    }

    static func reviewThreadCount(in data: Data) -> Int? {
        try? GraphQLResponse<ConversationResponse.ThreadCountPayload>.decode(data).data?.repository?.pullRequest?.reviewThreads.totalCount
    }

    static func parse(_ data: Data) throws -> PRConversation {
        let payload = try GraphQLResponse<ConversationResponse.Payload>.decode(data, with: StateCoding.decoder()).payload()
        guard let pr = payload?.repository?.pullRequest else { throw GitHubError.graphQL("no such pull request") }
        var conversation = PRConversation(
            url: pr.url, updatedAt: pr.updatedAt, viewer: payload?.viewer?.login ?? "", state: pr.state,
            isDraft: pr.isDraft, mergeable: pr.mergeable, mergeStateStatus: pr.mergeStateStatus,
            reviewDecision: pr.reviewDecision)
        conversation.title = pr.title ?? ""
        conversation.body = pr.body ?? ""
        conversation.bodyHTML = pr.bodyHTML
        conversation.headRef = pr.headRefName
        conversation.baseRef = pr.baseRefName
        conversation.author = pr.author?.actor
        conversation.createdAt = pr.createdAt
        applySubject(from: data, to: &conversation)
        conversation.can.review = !conversation.viewerDidAuthor && conversation.can.comment && pr.state == "OPEN"
        conversation.reviewers = reviewers(pr)
        let rollup = pr.commits.nodes.first?.commit.statusCheckRollup
        conversation.checksState = rollup?.state
        conversation.checks = (rollup?.contexts.nodes ?? []).compactMap(\.entry).sorted { $0.state < $1.state }
        conversation.unresolvedThreads = pr.reviewThreads.nodes.count { !$0.isResolved }
        conversation.items = TimelineBuilder(url: pr.url, nodes: pr.timelineItems.nodes, threads: pr.reviewThreads.nodes).items()
        return conversation
    }

    static func parseIssue(_ data: Data) throws -> PRConversation {
        let payload = try GraphQLResponse<ConversationResponse.IssuePayload>.decode(data, with: StateCoding.decoder()).payload()
        guard let issue = payload?.repository?.issue else { throw GitHubError.graphQL("no such issue") }
        var conversation = PRConversation(
            url: issue.url, updatedAt: issue.updatedAt, viewer: payload?.viewer?.login ?? "", state: issue.state, isDraft: false,
            isIssue: true, stateReason: issue.stateReason, title: issue.title, body: issue.body, mergeable: "UNKNOWN")
        conversation.author = issue.author?.actor
        conversation.bodyHTML = issue.bodyHTML
        conversation.createdAt = issue.createdAt
        applySubject(from: data, to: &conversation)
        conversation.items = TimelineBuilder(url: issue.url, nodes: issue.timelineItems.nodes, threads: []).items()
        return conversation
    }

    /// The fields a PR and an issue share: ids, the viewer's abilities, reactions, labels and assignees.
    private static func applySubject(from data: Data, to conversation: inout PRConversation) {
        guard let payload = try? GraphQLResponse<ConversationResponse.SubjectPayload>.decode(data).data,
              let subject = payload.repository?.pullRequest ?? payload.repository?.issue
        else { return }
        let writer = ViewerAbilities.canWrite(payload.repository?.viewerPermission)
        conversation.id = subject.id ?? ""
        conversation.viewerAvatarURL = payload.viewer?.avatarUrl
        conversation.viewerDidAuthor = subject.viewerDidAuthor ?? false
        conversation.can = ViewerAbilities(
            update: subject.viewerCanUpdate ?? false, react: subject.viewerCanReact ?? false,
            comment: subject.id != nil && (subject.locked == false || writer), close: subject.viewerCanClose ?? false,
            reopen: subject.viewerCanReopen ?? false, label: subject.viewerCanLabel ?? false,
            assign: subject.viewerCanAssign ?? false, merge: writer)
        conversation.reactions = subject.reactionGroups.reactions
        conversation.labels = (subject.labels?.nodes ?? []).map {
            PRLabel(name: $0.name, color: $0.color, id: $0.id, description: $0.description)
        }
        conversation.assignees = (subject.assignees?.nodes ?? []).map {
            GitHubActor(login: $0.login, isBot: false, avatarURL: $0.avatarUrl, id: $0.id)
        }
    }

    // MARK: - Labels and assignees, read-only

    static let labelsQuery = """
        query($owner: String!, $name: String!) {
          repository(owner: $owner, name: $name) { labels(first: 100, orderBy: {field: NAME, direction: ASC}) {
            nodes { id name color description }
          } }
        }
        """

    static let assignableQuery = """
        query($owner: String!, $name: String!, $q: String!) {
          viewer { id login avatarUrl(size: 48) }
          repository(owner: $owner, name: $name) { assignableUsers(query: $q, first: 20) { nodes { id login name avatarUrl(size: 48) } } }
        }
        """

    static let mentionableQuery = """
        query($owner: String!, $name: String!, $q: String!) {
          repository(owner: $owner, name: $name) { mentionableUsers(query: $q, first: 8) { nodes { login name avatarUrl(size: 48) } } }
        }
        """

    /// Who an `@` in a comment can name, matching `query` by login or name.
    @concurrent static func mentionable(repo: String, query: String) async throws -> [MentionCandidate] {
        guard let (owner, name) = GitHubRepo.split(repo) else { return [] }
        let data = try await GraphQL.run(mentionableQuery, ["owner": owner, "name": name, "q": query])
        return try parseMentionable(data)
    }

    static func parseMentionable(_ data: Data) throws -> [MentionCandidate] {
        let payload = try GraphQLResponse<ConversationResponse.MentionablePayload>.decode(data).payload()
        return (payload?.repository?.mentionableUsers.nodes ?? []).map {
            MentionCandidate(login: $0.login, name: $0.name, avatarURL: $0.avatarUrl)
        }
    }

    static let issueFields = "__typename ... on Issue { number title state stateReason } ... on PullRequest { number title state isDraft }"
    static let issueSearchQuery = """
        query($q: String!) { search(type: ISSUE, query: $q, first: 8) { nodes { \(issueFields) } } }
        """
    static let issueByNumberQuery = """
        query($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) { issueOrPullRequest(number: $number) { \(issueFields) } }
        }
        """

    /// What a `#` in a comment can name: the repo's issues and pull requests matching `query`, or the recently updated
    /// ones; a number typed in full comes first.
    @concurrent static func referable(repo: String, query: String) async throws -> [IssueCandidate] {
        guard let (owner, name) = GitHubRepo.split(repo) else { return [] }
        let search = query.isEmpty ? "repo:\(repo) sort:updated-desc" : "repo:\(repo) \(query)"
        async let found = GraphQL.run(issueSearchQuery, ["q": search])
        var exact: [IssueCandidate] = []
        if let number = Int(query), number > 0,
           let data = try? await GraphQL.run(issueByNumberQuery, ["owner": owner, "name": name, "number": number]) {
            exact = (try? parseIssueByNumber(data)) ?? []
        }
        let matches = try parseIssueSearch(try await found)
        return exact + matches.filter { !exact.contains($0) }
    }

    static func parseIssueSearch(_ data: Data) throws -> [IssueCandidate] {
        let payload = try GraphQLResponse<ConversationResponse.IssueSearchPayload>.decode(data).payload()
        return (payload?.search.nodes ?? []).compactMap(\.candidate)
    }

    static func parseIssueByNumber(_ data: Data) throws -> [IssueCandidate] {
        let payload = try GraphQLResponse<ConversationResponse.IssueByNumberPayload>.decode(data).payload()
        return [payload?.repository?.issueOrPullRequest?.candidate].compactMap { $0 }
    }

    @MainActor private static var emojiList: Task<[EmojiCandidate], any Error>?

    /// GitHub's emoji shortcodes, fetched once for the app's lifetime; a failed fetch is retried on the next ask.
    @MainActor static func emojis() async throws -> [EmojiCandidate] {
        let task = emojiList ?? Task { try parseEmojis(Data(try await Shell.run(["gh", "api", "emojis"]).utf8)) }
        emojiList = task
        do { return try await task.value } catch { emojiList = nil; throw error }
    }

    /// `gh api emojis` maps each name to an image whose file names the unicode code points, as in `unicode/1f468-200d-1f469.png`.
    static func parseEmojis(_ data: Data) throws -> [EmojiCandidate] {
        let images = try JSONDecoder().decode([String: String].self, from: data)
        return images.map { name, url in EmojiCandidate(name: name, glyph: emojiGlyph(url), imageURL: url) }
            .sorted { $0.name < $1.name }
    }

    /// The file name leaves out zero-width joiners and variation selectors, so they are put back: a joiner between people
    /// and objects, but not before a keycap, tag, skin tone or a flag's second letter, and FE0F after text-style symbols.
    static func emojiGlyph(_ url: String) -> String? {
        guard let path = URL(string: url)?.path(), path.contains("/unicode/") else { return nil }
        let points = (path as NSString).lastPathComponent.replacing(".png", with: "").split(separator: "-")
        let scalars = points.compactMap { UInt32($0, radix: 16).flatMap(Unicode.Scalar.init) }
        guard !scalars.isEmpty, scalars.count == points.count else { return nil }
        var glyph = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            let attaches = scalar == "\u{20E3}" || (0xE0020...0xE007F).contains(scalar.value) || scalar.properties.isEmojiModifier
                || (isRegionalIndicator(scalar) && index > 0 && isRegionalIndicator(scalars[index - 1]))
            if index > 0 && !attaches { glyph.append("\u{200D}") }
            glyph.append(scalar)
            let nextAttaches = index + 1 < scalars.count && scalars[index + 1].properties.isEmojiModifier
            if !attaches && !scalar.properties.isEmojiPresentation && !nextAttaches { glyph.append("\u{FE0F}") }
        }
        return String(glyph)
    }

    private static func isRegionalIndicator(_ scalar: Unicode.Scalar) -> Bool {
        (0x1F1E6...0x1F1FF).contains(scalar.value)
    }

    /// Up to `limit` shortcodes containing `query`: names starting with it first, then a word in them, shorter names first.
    static func matchingEmoji(_ query: String, in emojis: [EmojiCandidate], limit: Int = 8) -> [EmojiCandidate] {
        let needle = query.lowercased()
        func rank(_ emoji: EmojiCandidate) -> Int? {
            if emoji.name.hasPrefix(needle) { return 0 }
            if emoji.name.contains("_" + needle) { return 1 }
            return emoji.name.contains(needle) ? 2 : nil
        }
        let ranked = emojis.compactMap { emoji in rank(emoji).map { (rank: $0, emoji: emoji) } }
        return ranked.sorted { ($0.rank, $0.emoji.name.count, $0.emoji.name) < ($1.rank, $1.emoji.name.count, $1.emoji.name) }
            .prefix(limit).map(\.emoji)
    }

    /// Every label the repo has, by name.
    @concurrent static func labels(repo: String) async throws -> [PRLabel] {
        guard let (owner, name) = GitHubRepo.split(repo) else { return [] }
        let data = try await GraphQL.run(labelsQuery, ["owner": owner, "name": name])
        return try parseLabels(data)
    }

    static func parseLabels(_ data: Data) throws -> [PRLabel] {
        let payload = try GraphQLResponse<ConversationResponse.LabelsPayload>.decode(data).payload()
        return (payload?.repository?.labels.nodes ?? []).map {
            PRLabel(name: $0.name, color: $0.color, id: $0.id, description: $0.description)
        }
    }

    /// People who can be assigned matching `query`, the viewer first.
    @concurrent static func assignable(repo: String, query: String) async throws -> [GitHubActor] {
        guard let (owner, name) = GitHubRepo.split(repo) else { return [] }
        let data = try await GraphQL.run(assignableQuery, ["owner": owner, "name": name, "q": query])
        let payload = try GraphQLResponse<ConversationResponse.AssignablePayload>.decode(data).payload()
        var users = (payload?.repository?.assignableUsers.nodes ?? []).map {
            GitHubActor(login: $0.login, isBot: false, avatarURL: $0.avatarUrl, id: $0.id)
        }
        if let viewer = payload?.viewer, query.isEmpty || viewer.login.localizedCaseInsensitiveContains(query) {
            users.removeAll { $0.login == viewer.login }
            users.insert(GitHubActor(login: viewer.login, isBot: false, avatarURL: viewer.avatarUrl, id: viewer.id), at: 0)
        }
        return users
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
    let url: String
    let nodes: [ConversationResponse.Node]
    let threads: [ConversationResponse.Thread]

    func items() -> [TimelineItem] {
        let reviewIds = Set(nodes.compactMap { $0.__typename == "PullRequestReview" ? $0.id : nil })
        var byReview: [String: [ConversationThread]] = [:]
        var reviewOrder: [String] = []
        for thread in threads {
            for (reviewId, part) in parts(of: thread) {
                if byReview[reviewId] == nil { reviewOrder.append(reviewId) }
                byReview[reviewId, default: []].append(part)
            }
        }
        // A merged PR can't reopen, so a closing at or after its merge is the merge's own, which GitHub doesn't show.
        let mergedAt = nodes.filter { $0.__typename == "MergedEvent" }.compactMap(\.createdAt).min()
        var items: [TimelineItem] = []
        for node in nodes {
            guard var item = item(for: node) else { continue }
            if item.kind == .closed, let mergedAt, item.at >= mergedAt { continue }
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
                id: "\(thread.id)-\(reviewId)", threadId: thread.id,
                can: ThreadAbilities(
                    reply: thread.viewerCanReply ?? false, resolve: thread.viewerCanResolve ?? false,
                    unresolve: thread.viewerCanUnresolve ?? false),
                path: thread.path, line: thread.line ?? thread.originalLine,
                startLine: thread.line != nil ? thread.startLine : thread.originalStartLine,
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
            var item = TimelineItem(id: id, kind: .comment, at: at, actor: actor, url: node.url, body: node.body ?? "")
            item.bodyHTML = node.bodyHTML
            item.can = node.abilities
            item.reactions = node.reactionGroups.reactions
            return item
        case "PullRequestReview":
            guard let at, node.state != "PENDING" else { return nil }
            var item = TimelineItem(
                id: id, kind: .review, at: at, actor: actor, url: node.url,
                body: (node.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines), verdict: node.state)
            item.bodyHTML = node.bodyHTML
            item.can = node.abilities
            item.can.delete = false
            item.reactions = node.reactionGroups.reactions
            return item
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
        var item = TimelineItem(id: id, kind: .comment, at: at, actor: actor, url: node.url ?? url)
        switch node.__typename {
        case "ReviewRequestedEvent":
            item.kind = .reviewRequested
            item.detail = node.requestedReviewer?.displayName
        case "ReadyForReviewEvent": item.kind = .readyForReview
        case "ConvertToDraftEvent": item.kind = .convertedToDraft
        case "MergedEvent":
            item.kind = .merged
            item.detail = node.commit?.abbreviatedOid
        case "ClosedEvent":
            item.kind = .closed
            item.detail = node.stateReason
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
        var pullRequest: PullRequest?
    }
    struct IssuePayload: Decodable {
        struct Repository: Decodable {
            var viewerPermission: String?
            var issue: Issue?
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

    struct LabelsPayload: Decodable {
        struct Repository: Decodable { var labels: Connection<Subject.Label> }
        var repository: Repository?
    }

    struct AssignablePayload: Decodable {
        struct User: Decodable {
            var id: String
            var login: String
            var name: String?
            var avatarUrl: String?
        }
        struct Repository: Decodable { var assignableUsers: Connection<User> }
        var viewer: User?
        var repository: Repository?
    }

    struct MentionablePayload: Decodable {
        struct User: Decodable {
            var login: String
            var name: String?
            var avatarUrl: String?
        }
        struct Repository: Decodable { var mentionableUsers: Connection<User> }
        var repository: Repository?
    }

    /// An `Issue` or `PullRequest` node, read into what a `#` suggestion shows.
    struct IssueNode: Decodable {
        var __typename: String
        var number: Int?
        var title: String?
        var state: String?
        var stateReason: String?
        var isDraft: Bool?

        var candidate: IssueCandidate? {
            guard let number, let title, let state else { return nil }
            let isIssue = __typename == "Issue"
            let shown = switch state {
            case "MERGED": "merged"
            case "CLOSED" where isIssue: stateReason == "COMPLETED" || stateReason == nil ? "completed" : "not-planned"
            case "CLOSED": "closed"
            default: isDraft == true ? "draft" : "open"
            }
            return IssueCandidate(number: number, title: title, state: shown, isIssue: isIssue)
        }
    }

    struct IssueSearchPayload: Decodable {
        var search: Connection<IssueNode>
    }

    struct IssueByNumberPayload: Decodable {
        struct Repository: Decodable { var issueOrPullRequest: IssueNode? }
        var repository: Repository?
    }

    /// The query's payload again, read for the review thread count only.
    struct ThreadCountPayload: Decodable {
        struct Repository: Decodable { var pullRequest: PullRequest? }
        struct PullRequest: Decodable { var reviewThreads: Count }
        struct Count: Decodable { var totalCount: Int }
        var repository: Repository?
    }

    /// The query's payload again, read for the shared fields only.
    struct SubjectPayload: Decodable {
        struct Repository: Decodable {
            var viewerPermission: String?
            var pullRequest: Subject?
            var issue: Subject?
        }
        var viewer: Viewer?
        var repository: Repository?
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
        var commits: Connection<CommitNode>
        var reviewThreads: Connection<Thread>
        var timelineItems: Connection<Node>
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
