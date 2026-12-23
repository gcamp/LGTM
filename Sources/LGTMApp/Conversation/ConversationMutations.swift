import Foundation

/// A change to a PR or issue on GitHub, kept as the `gh api graphql` call that makes it so tests can check it.
enum ConversationMutation: Hashable, Sendable {
    /// The three kinds of comment GitHub edits and deletes with different mutations.
    enum CommentKind: String, Hashable, Sendable {
        case issueComment = "IssueComment"
        case reviewComment = "PullRequestReviewComment"
        case review = "PullRequestReview"
    }

    enum ReviewEvent: String, Hashable, Sendable {
        case comment = "COMMENT"
        case approve = "APPROVE"
        case requestChanges = "REQUEST_CHANGES"
    }

    enum CloseReason: String, Hashable, Sendable {
        case completed = "COMPLETED"
        case notPlanned = "NOT_PLANNED"
    }

    case comment(subjectId: String, body: String)
    case reply(threadId: String, body: String)
    case resolve(threadId: String)
    case unresolve(threadId: String)
    case editComment(CommentKind, id: String, body: String)
    case deleteComment(CommentKind, id: String)
    case react(subjectId: String, content: String)
    case unreact(subjectId: String, content: String)
    case markReady(pullRequestId: String)
    case convertToDraft(pullRequestId: String)
    case closePullRequest(id: String)
    case reopenPullRequest(id: String)
    case closeIssue(id: String, reason: CloseReason)
    case reopenIssue(id: String)
    /// `commit` pins the review to the head the user saw; GitHub shows it as outdated once the branch moves.
    case review(pullRequestId: String, event: ReviewEvent, body: String, commit: String? = nil)
    /// A review with line comments, whose threads go as JSON on stdin since `-f` can't send a list of objects.
    case submitReview(pullRequestId: String, event: ReviewEvent, body: String, threads: [DraftReviewThread], commit: String? = nil)
    case addLabel(subjectId: String, label: PRLabel)
    case removeLabel(subjectId: String, label: PRLabel)
    case addAssignee(subjectId: String, user: GitHubActor)
    case removeAssignee(subjectId: String, user: GitHubActor)
    case editPullRequest(id: String, title: String, body: String)
    case editIssue(id: String, title: String, body: String)

    var arguments: [String] {
        switch self {
        case .comment(let subjectId, let body):
            GraphQL.arguments(Self.addComment, ["subject": subjectId, "body": body])
        case .reply(let threadId, let body):
            GraphQL.arguments(Self.addReply, ["thread": threadId, "body": body])
        case .resolve(let threadId):
            GraphQL.arguments(Self.resolveThread, ["thread": threadId])
        case .unresolve(let threadId):
            GraphQL.arguments(Self.unresolveThread, ["thread": threadId])
        case .editComment(let kind, let id, let body):
            GraphQL.arguments(Self.edit(kind), ["id": id, "body": body])
        case .deleteComment(let kind, let id):
            GraphQL.arguments(Self.delete(kind), ["id": id])
        case .react(let subjectId, let content):
            GraphQL.arguments(Self.addReaction, ["subject": subjectId, "content": content])
        case .unreact(let subjectId, let content):
            GraphQL.arguments(Self.removeReaction, ["subject": subjectId, "content": content])
        case .markReady(let id):
            GraphQL.arguments(Self.markReadyForReview, ["pr": id])
        case .convertToDraft(let id):
            GraphQL.arguments(Self.convertPullRequestToDraft, ["pr": id])
        case .closePullRequest(let id):
            GraphQL.arguments(Self.closePR, ["pr": id])
        case .reopenPullRequest(let id):
            GraphQL.arguments(Self.reopenPR, ["pr": id])
        case .closeIssue(let id, let reason):
            GraphQL.arguments(Self.closeIssueMutation, ["issue": id, "reason": reason.rawValue])
        case .reopenIssue(let id):
            GraphQL.arguments(Self.reopenIssueMutation, ["issue": id])
        case .review(let id, let event, let body, nil):
            GraphQL.arguments(Self.addReview, ["pr": id, "event": event.rawValue, "body": body])
        case .review(let id, let event, let body, let commit?):
            GraphQL.arguments(Self.addReviewAtCommit, ["pr": id, "event": event.rawValue, "body": body, "commit": commit])
        case .submitReview:
            ["gh", "api", "graphql", "--input", "-"]
        case .addLabel(let subjectId, let label):
            GraphQL.arguments(Self.addLabels, ["subject": subjectId, "labels": [label.id ?? ""]])
        case .removeLabel(let subjectId, let label):
            GraphQL.arguments(Self.removeLabels, ["subject": subjectId, "labels": [label.id ?? ""]])
        case .addAssignee(let subjectId, let user):
            GraphQL.arguments(Self.addAssignees, ["subject": subjectId, "users": [user.id ?? ""]])
        case .removeAssignee(let subjectId, let user):
            GraphQL.arguments(Self.removeAssignees, ["subject": subjectId, "users": [user.id ?? ""]])
        case .editPullRequest(let id, let title, let body):
            GraphQL.arguments(Self.updatePullRequest, ["id": id, "title": title, "body": body])
        case .editIssue(let id, let title, let body):
            GraphQL.arguments(Self.updateIssue, ["id": id, "title": title, "body": body])
        }
    }

    /// The request body `--input -` reads; nil for the mutations that pass their variables as fields.
    var input: String? {
        guard case .submitReview(let id, let event, let body, let threads, let commit) = self else { return nil }
        let request = ReviewRequestBody(
            query: commit == nil ? Self.addReviewWithThreads : Self.addReviewWithThreadsAtCommit,
            variables: .init(pr: id, event: event.rawValue, body: body, threads: threads, commit: commit))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(request)).map { String(decoding: $0, as: UTF8.self) }
    }

    private struct ReviewRequestBody: Encodable {
        struct Variables: Encodable {
            var pr: String
            var event: String
            var body: String
            var threads: [DraftReviewThread]
            var commit: String?
        }
        var query: String
        var variables: Variables
    }

    /// For "Couldn't …" when GitHub refuses.
    var verb: String {
        switch self {
        case .comment: "comment"
        case .reply: "reply"
        case .resolve: "resolve the conversation"
        case .unresolve: "unresolve the conversation"
        case .editComment: "edit the comment"
        case .deleteComment: "delete the comment"
        case .react, .unreact: "react"
        case .markReady: "mark the pull request ready for review"
        case .convertToDraft: "convert the pull request to a draft"
        case .closePullRequest: "close the pull request"
        case .reopenPullRequest: "reopen the pull request"
        case .closeIssue: "close the issue"
        case .reopenIssue: "reopen the issue"
        case .review, .submitReview: "submit the review"
        case .addLabel(_, let label): "add the \(label.name) label"
        case .removeLabel(_, let label): "remove the \(label.name) label"
        case .addAssignee(_, let user): "assign \(user.login)"
        case .removeAssignee(_, let user): "unassign \(user.login)"
        case .editPullRequest, .editIssue: "save the title and description"
        }
    }

    // MARK: - Documents

    static let addComment = """
        mutation($subject: ID!, $body: String!) { addComment(input: {subjectId: $subject, body: $body}) { clientMutationId } }
        """
    static let addReply = """
        mutation($thread: ID!, $body: String!) {
          addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $thread, body: $body}) { clientMutationId }
        }
        """
    static let resolveThread = """
        mutation($thread: ID!) { resolveReviewThread(input: {threadId: $thread}) { clientMutationId } }
        """
    static let unresolveThread = """
        mutation($thread: ID!) { unresolveReviewThread(input: {threadId: $thread}) { clientMutationId } }
        """
    static let addReaction = """
        mutation($subject: ID!, $content: ReactionContent!) {
          addReaction(input: {subjectId: $subject, content: $content}) { clientMutationId }
        }
        """
    static let removeReaction = """
        mutation($subject: ID!, $content: ReactionContent!) {
          removeReaction(input: {subjectId: $subject, content: $content}) { clientMutationId }
        }
        """
    static let markReadyForReview = """
        mutation($pr: ID!) { markPullRequestReadyForReview(input: {pullRequestId: $pr}) { clientMutationId } }
        """
    static let convertPullRequestToDraft = """
        mutation($pr: ID!) { convertPullRequestToDraft(input: {pullRequestId: $pr}) { clientMutationId } }
        """
    static let closePR = """
        mutation($pr: ID!) { closePullRequest(input: {pullRequestId: $pr}) { clientMutationId } }
        """
    static let reopenPR = """
        mutation($pr: ID!) { reopenPullRequest(input: {pullRequestId: $pr}) { clientMutationId } }
        """
    static let closeIssueMutation = """
        mutation($issue: ID!, $reason: IssueClosedStateReason!) {
          closeIssue(input: {issueId: $issue, stateReason: $reason}) { clientMutationId }
        }
        """
    static let reopenIssueMutation = """
        mutation($issue: ID!) { reopenIssue(input: {issueId: $issue}) { clientMutationId } }
        """
    static let addReview = """
        mutation($pr: ID!, $event: PullRequestReviewEvent!, $body: String!) {
          addPullRequestReview(input: {pullRequestId: $pr, event: $event, body: $body}) { clientMutationId }
        }
        """
    static let addReviewAtCommit = """
        mutation($pr: ID!, $event: PullRequestReviewEvent!, $body: String!, $commit: GitObjectID!) {
          addPullRequestReview(input: {pullRequestId: $pr, event: $event, body: $body, commitOID: $commit}) { clientMutationId }
        }
        """
    static let addReviewWithThreadsAtCommit = """
        mutation($pr: ID!, $event: PullRequestReviewEvent!, $body: String!, $threads: [DraftPullRequestReviewThread!]!, $commit: GitObjectID!) {
          addPullRequestReview(input: {pullRequestId: $pr, event: $event, body: $body, threads: $threads, commitOID: $commit}) {
            clientMutationId
          }
        }
        """
    static let addReviewWithThreads = """
        mutation($pr: ID!, $event: PullRequestReviewEvent!, $body: String!, $threads: [DraftPullRequestReviewThread!]!) {
          addPullRequestReview(input: {pullRequestId: $pr, event: $event, body: $body, threads: $threads}) { clientMutationId }
        }
        """
    static let addLabels = """
        mutation($subject: ID!, $labels: [ID!]!) {
          addLabelsToLabelable(input: {labelableId: $subject, labelIds: $labels}) { clientMutationId }
        }
        """
    static let removeLabels = """
        mutation($subject: ID!, $labels: [ID!]!) {
          removeLabelsFromLabelable(input: {labelableId: $subject, labelIds: $labels}) { clientMutationId }
        }
        """
    static let addAssignees = """
        mutation($subject: ID!, $users: [ID!]!) {
          addAssigneesToAssignable(input: {assignableId: $subject, assigneeIds: $users}) { clientMutationId }
        }
        """
    static let removeAssignees = """
        mutation($subject: ID!, $users: [ID!]!) {
          removeAssigneesFromAssignable(input: {assignableId: $subject, assigneeIds: $users}) { clientMutationId }
        }
        """
    static let updatePullRequest = """
        mutation($id: ID!, $title: String!, $body: String!) {
          updatePullRequest(input: {pullRequestId: $id, title: $title, body: $body}) { clientMutationId }
        }
        """
    static let updateIssue = """
        mutation($id: ID!, $title: String!, $body: String!) { updateIssue(input: {id: $id, title: $title, body: $body}) { clientMutationId } }
        """

    static func edit(_ kind: CommentKind) -> String {
        switch kind {
        case .issueComment:
            "mutation($id: ID!, $body: String!) { updateIssueComment(input: {id: $id, body: $body}) { clientMutationId } }"
        case .reviewComment:
            """
            mutation($id: ID!, $body: String!) {
              updatePullRequestReviewComment(input: {pullRequestReviewCommentId: $id, body: $body}) { clientMutationId }
            }
            """
        case .review:
            """
            mutation($id: ID!, $body: String!) {
              updatePullRequestReview(input: {pullRequestReviewId: $id, body: $body}) { clientMutationId }
            }
            """
        }
    }

    /// Only a pending review can be deleted; requests never ask for one.
    static func delete(_ kind: CommentKind) -> String {
        switch kind {
        case .issueComment:
            "mutation($id: ID!) { deleteIssueComment(input: {id: $id}) { clientMutationId } }"
        case .review:
            "mutation($id: ID!) { deletePullRequestReview(input: {pullRequestReviewId: $id}) { clientMutationId } }"
        case .reviewComment:
            "mutation($id: ID!) { deletePullRequestReviewComment(input: {id: $id}) { clientMutationId } }"
        }
    }
}

/// What the page asks for when the user acts on the conversation; checked against the viewer's abilities in Swift too.
struct ConversationRequest: Decodable, Hashable, Sendable {
    var action: String
    var token: String?          // echoed back so the page knows which form to clear
    var id: String?             // the comment, review or thread acted on
    var kind: String?           // a comment's `CommentKind` raw value
    var body: String?
    var content: String?        // a reaction
    var event: String?          // a review's `ReviewEvent` raw value
    var reason: String?         // an issue's `CloseReason` raw value

    /// The mutations to run, in order, or nil when the viewer may not do it or the request is malformed.
    func mutations(for conversation: PRConversation) -> [ConversationMutation]? {
        let can = conversation.can
        let subject = conversation.id
        let text = (body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let comment: [ConversationMutation] = text.isEmpty ? [] : [.comment(subjectId: subject, body: text)]
        guard !subject.isEmpty else { return nil }
        switch action {
        case "comment":
            return can.comment && !text.isEmpty ? comment : nil
        case "close":
            guard can.close, conversation.state == "OPEN", can.comment || text.isEmpty else { return nil }
            if conversation.isIssue {
                let reason = reason.flatMap(ConversationMutation.CloseReason.init(rawValue:)) ?? .completed
                return comment + [.closeIssue(id: subject, reason: reason)]
            }
            return comment + [.closePullRequest(id: subject)]
        case "reopen":
            guard can.reopen, conversation.state == "CLOSED", can.comment || text.isEmpty else { return nil }
            let reopen: ConversationMutation = conversation.isIssue ? .reopenIssue(id: subject) : .reopenPullRequest(id: subject)
            return [reopen] + comment
        case "reply":
            guard let thread = thread(id, in: conversation), thread.can.reply, !text.isEmpty else { return nil }
            return [.reply(threadId: thread.threadId, body: text)]
        case "resolve":
            guard let thread = thread(id, in: conversation), thread.can.resolve else { return nil }
            return [.resolve(threadId: thread.threadId)]
        case "unresolve":
            guard let thread = thread(id, in: conversation), thread.can.unresolve else { return nil }
            return [.unresolve(threadId: thread.threadId)]
        case "edit":
            guard let id, let kind = kind.flatMap(ConversationMutation.CommentKind.init(rawValue:)),
                  conversation.abilities(ofComment: id)?.update == true, !text.isEmpty || kind == .review
            else { return nil }
            return [.editComment(kind, id: id, body: text)]
        case "delete":
            guard let id, let kind = kind.flatMap(ConversationMutation.CommentKind.init(rawValue:)), kind != .review,
                  conversation.abilities(ofComment: id)?.delete == true
            else { return nil }
            return [.deleteComment(kind, id: id)]
        case "react":
            guard let id, let content, ReactionGroup.contents.contains(content) else { return nil }
            let canReact = id == subject ? can.react : conversation.abilities(ofComment: id)?.react == true
            guard canReact else { return nil }
            let reacted = conversation.reactions(of: id).contains { $0.content == content && $0.viewerHasReacted }
            return [reacted ? .unreact(subjectId: id, content: content) : .react(subjectId: id, content: content)]
        case "ready":
            guard !conversation.isIssue, conversation.isDraft, conversation.state == "OPEN", can.update else { return nil }
            return [.markReady(pullRequestId: subject)]
        case "draft":
            guard !conversation.isIssue, !conversation.isDraft, conversation.state == "OPEN", can.update else { return nil }
            return [.convertToDraft(pullRequestId: subject)]
        case "review":
            guard !conversation.isIssue, conversation.state == "OPEN", can.review,
                  let event = event.flatMap(ConversationMutation.ReviewEvent.init(rawValue:)),
                  event == .approve || !text.isEmpty
            else { return nil }
            return [.review(pullRequestId: subject, event: event, body: text)]
        default:
            return nil
        }
    }

    private func thread(_ id: String?, in conversation: PRConversation) -> ConversationThread? {
        guard let id else { return nil }
        return conversation.items.lazy.flatMap(\.threads).first { $0.threadId == id }
    }
}

extension PRConversation {
    /// A timeline comment's, review's or thread comment's abilities.
    func abilities(ofComment id: String) -> CommentAbilities? {
        for item in items {
            if item.id == id && (item.kind == .comment || item.kind == .review) { return item.can }
            for thread in item.threads {
                if let comment = thread.comments.first(where: { $0.id == id }) { return comment.can }
            }
        }
        return nil
    }

    /// The description's reactions when `id` is the PR's or issue's, else the comment's.
    func reactions(of id: String) -> [ReactionGroup] {
        if id == self.id { return reactions }
        for item in items {
            if item.id == id { return item.reactions }
            for thread in item.threads {
                if let comment = thread.comments.first(where: { $0.id == id }) { return comment.reactions }
            }
        }
        return []
    }

    /// The viewer as an author of what they just wrote.
    var viewerActor: GitHubActor {
        GitHubActor(login: viewer, isBot: false, avatarURL: viewerAvatarURL)
    }

    /// The conversation as it will be once `mutation` lands, shown until the refetch replaces it.
    func applying(_ mutation: ConversationMutation, at now: Date = .now) -> PRConversation {
        var copy = self
        switch mutation {
        case .comment(_, let body):
            var item = TimelineItem(id: "pending-\(UUID().uuidString)", kind: .comment, at: now, actor: viewerActor, body: body)
            item.pending = true
            copy.items.insert(item, at: 0)
        case .review(_, let event, let body, _), .submitReview(_, let event, let body, _, _):
            let verdict = event == .approve ? GitHubClient.verdict("APPROVED", authorCanPush: can.merge) : event == .requestChanges ? "CHANGES_REQUESTED" : "COMMENTED"
            var item = TimelineItem(
                id: "pending-\(UUID().uuidString)", kind: .review, at: now, actor: viewerActor, body: body, verdict: verdict)
            item.pending = true
            copy.items.insert(item, at: 0)
            copy.noteViewerReview(verdict)
        case .reply(let threadId, let body):
            let reply = ConversationComment(id: "pending-\(UUID().uuidString)", author: viewerActor, body: body, at: now)
            copy.updateThreads(threadId) { $0.comments.append(reply) }
        case .resolve(let threadId):
            guard hasThread(threadId, resolved: false) else { break }
            copy.updateThreads(threadId) { Self.setResolved(&$0, true, by: viewer) }
            copy.unresolvedThreads = max(0, unresolvedThreads - 1)
        case .unresolve(let threadId):
            guard hasThread(threadId, resolved: true) else { break }
            copy.updateThreads(threadId) { Self.setResolved(&$0, false, by: viewer) }
            copy.unresolvedThreads += 1
        case .editComment(_, let id, let body):
            copy.setBody(of: id, to: body)
        case .deleteComment(_, let id):
            copy.items.removeAll { $0.id == id && $0.kind == .comment }
            for index in copy.items.indices {
                for thread in copy.items[index].threads.indices {
                    copy.items[index].threads[thread].comments.removeAll { $0.id == id }
                }
            }
        case .react(let id, let content), .unreact(let id, let content):
            let adding = if case .react = mutation { true } else { false }
            if id == self.id {
                copy.reactions = Self.toggled(reactions, content: content, adding: adding)
            } else {
                copy.updateReactions(id) { Self.toggled($0, content: content, adding: adding) }
            }
        case .markReady: copy.isDraft = false
        case .convertToDraft: copy.isDraft = true
        case .closePullRequest: copy.state = "CLOSED"
        case .reopenPullRequest, .reopenIssue:
            copy.state = "OPEN"
            copy.stateReason = isIssue ? "REOPENED" : nil
        case .closeIssue(_, let reason):
            copy.state = "CLOSED"
            copy.stateReason = reason.rawValue
        case .addLabel(_, let label):
            if !labels.contains(where: { $0.id == label.id }) { copy.labels.append(label) }
        case .removeLabel(_, let label): copy.labels.removeAll { $0.id == label.id }
        case .addAssignee(_, let user):
            if !assignees.contains(where: { $0.login == user.login }) { copy.assignees.append(user) }
        case .removeAssignee(_, let user): copy.assignees.removeAll { $0.login == user.login }
        case .editPullRequest(_, let title, let body), .editIssue(_, let title, let body):
            copy.title = title
            copy.body = body
            copy.bodyHTML = nil
        }
        return copy
    }

    /// The viewer's place among the reviewers once their review lands; a comment answers a request but keeps a verdict.
    private mutating func noteViewerReview(_ verdict: String) {
        guard let index = reviewers.firstIndex(where: { $0.reviewer.login == viewer }) else {
            reviewers.append(ReviewerVerdict(reviewer: viewerActor, verdict: verdict))
            return
        }
        if verdict != "COMMENTED" || reviewers[index].verdict == "REQUESTED" { reviewers[index].verdict = verdict }
    }

    private static func setResolved(_ thread: inout ConversationThread, _ resolved: Bool, by login: String) {
        thread.isResolved = resolved
        thread.resolvedBy = resolved ? login : nil
        thread.can.resolve = !resolved
        thread.can.unresolve = resolved
    }

    static func toggled(_ groups: [ReactionGroup], content: String, adding: Bool) -> [ReactionGroup] {
        var groups = groups
        if let index = groups.firstIndex(where: { $0.content == content }) {
            guard groups[index].viewerHasReacted != adding else { return groups }
            groups[index].count += adding ? 1 : -1
            groups[index].viewerHasReacted = adding
            if groups[index].count <= 0 { groups.remove(at: index) }
        } else if adding {
            groups.append(ReactionGroup(content: content, count: 1, viewerHasReacted: true))
            let order = ReactionGroup.contents
            groups.sort { (order.firstIndex(of: $0.content) ?? 0) < (order.firstIndex(of: $1.content) ?? 0) }
        }
        return groups
    }

    /// Whether thread `threadId` is here and resolved as given, so reapplying a change doesn't count it twice.
    private func hasThread(_ threadId: String, resolved: Bool) -> Bool {
        items.contains { $0.threads.contains { $0.threadId == threadId && $0.isResolved == resolved } }
    }

    private mutating func updateThreads(_ threadId: String, _ change: (inout ConversationThread) -> Void) {
        for index in items.indices {
            for thread in items[index].threads.indices where items[index].threads[thread].threadId == threadId {
                change(&items[index].threads[thread])
            }
        }
    }

    private mutating func setBody(of id: String, to body: String) {
        for index in items.indices {
            if items[index].id == id { (items[index].body, items[index].bodyHTML) = (body, nil) }
            for thread in items[index].threads.indices {
                for c in items[index].threads[thread].comments.indices where items[index].threads[thread].comments[c].id == id {
                    items[index].threads[thread].comments[c].body = body
                    items[index].threads[thread].comments[c].bodyHTML = nil
                }
            }
        }
    }

    private mutating func updateReactions(_ id: String, _ change: ([ReactionGroup]) -> [ReactionGroup]) {
        for index in items.indices {
            if items[index].id == id { items[index].reactions = change(items[index].reactions) }
            for thread in items[index].threads.indices {
                for c in items[index].threads[thread].comments.indices where items[index].threads[thread].comments[c].id == id {
                    items[index].threads[thread].comments[c].reactions = change(items[index].threads[thread].comments[c].reactions)
                }
            }
        }
    }
}
