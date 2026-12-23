import Foundation

/// Turns the timeline nodes and review threads into items, newest first.
struct TimelineBuilder {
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
        // A reply shows only inside its thread's original review, as on GitHub; only threads started in an omitted review get an item.
        for reviewId in reviewOrder where !reviewIds.contains(reviewId) {
            guard let threads = byReview[reviewId]?.filter({ $0.replyTo == nil }),
                  let latest = threads.flatMap(\.comments).max(by: { $0.at < $1.at }) else { continue }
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
                isResolved: thread.isResolved, resolvedBy: thread.isResolved ? thread.resolvedBy?.login : nil, isOutdated: thread.isOutdated, hunk: hunk,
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
                body: (node.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                verdict: node.state.map { GitHubClient.verdict($0, authorCanPush: node.authorCanPushToRepository) })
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
