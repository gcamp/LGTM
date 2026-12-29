import Foundation

extension RemotePR {
    /// The PR as a freshly fetched conversation shows it.
    mutating func update(from conversation: PRConversation) {
        if !conversation.title.isEmpty { title = conversation.title }
        applyStatus(
            isDraft: conversation.isDraft, reviewDecision: conversation.reviewDecision, checks: conversation.checksState,
            mergeable: conversation.mergeable, mergeStateStatus: conversation.mergeStateStatus,
            blockedBelow: conversation.blockedBelow)
        handled = handled && section == .changesRequested
        if let feedback, conversation.answers(feedback) {
            self.feedback = nil
            if myTurnReason == .feedback { myTurnReason = nil }
        }
        if section != .awaitingReview { myTurnReason = nil }
        hasNoReviewers = conversation.hasNoReviewers
        updatedAt = max(updatedAt, conversation.updatedAt)
        stack = conversation.stack?.slot(of: number)
    }
}

extension RemotePR {
    /// The ready PR a publish just opened or marked ready, before search lists it.
    static func published(at url: URL, context: ReviewContext, listed: RemotePR?) -> RemotePR? {
        guard let ref = PullRequestRef.parse(url.absoluteString) else { return nil }
        var pr = listed ?? RemotePR(
            repo: ref.repo, number: ref.number, title: context.title, url: url, headRef: context.branch,
            isDraft: false, section: .awaitingReview, updatedAt: .now, baseRef: context.baseBranch)
        pr.isDraft = false
        if pr.section == .draft { pr.section = .awaitingReview }
        pr.updatedAt = max(pr.updatedAt, .now)
        return pr
    }
}

extension AppStore {
    /// Lists a PR just published at once and keeps it over polls until search reports it ready; search lags by minutes.
    func notePublished(_ pr: RemotePR) {
        publishedPRs[pr.id] = pr
        if let index = remotePRs.firstIndex(where: { $0.id == pr.id }) { remotePRs[index] = pr } else { remotePRs.append(pr) }
    }

    /// A poll's PRs, with those published since added or shown ready; given up on after ten minutes.
    func overlayingPublished(_ prs: [RemotePR]) -> [RemotePR] {
        var prs = prs
        for (id, published) in publishedPRs {
            if let index = prs.firstIndex(where: { $0.id == id }) {
                if prs[index].isDraft { prs[index] = published } else { publishedPRs[id] = nil }
            } else if published.updatedAt.timeIntervalSinceNow > -600 {
                prs.append(published)
            } else {
                publishedPRs[id] = nil
            }
        }
        return prs
    }

    /// Shows a conversation's state in the PR list at once, e.g. after marking it ready; search lags by minutes.
    func noteConversation(_ conversation: PRConversation, for target: ReviewTarget) {
        guard !conversation.isIssue, conversation.state == "OPEN",
              let index = remotePRs.firstIndex(where: { $0.target == target }) else { return }
        var pr = remotePRs[index]
        if conversation.updatedAt < pr.updatedAt, conversation.isDraft == pr.isDraft {
            // A change made here to a copy older than the poll, whose approval may have been dismissed since.
            if !conversation.title.isEmpty { pr.title = conversation.title }
        } else {
            freshConversations[pr.id] = conversation
            pr.update(from: conversation)
        }
        if pr != remotePRs[index] { remotePRs[index] = pr }
    }

    /// A poll's PRs, with conversations fetched since laid over those search hasn't caught up with.
    func overlayingFreshConversations(_ prs: [RemotePR]) -> [RemotePR] {
        prs.map { pr in
            guard let conversation = freshConversations[pr.id] else { return pr }
            guard conversation.updatedAt > pr.updatedAt else {
                freshConversations[pr.id] = nil
                return pr
            }
            var fresher = pr
            fresher.update(from: conversation)
            return fresher
        }
    }
}
