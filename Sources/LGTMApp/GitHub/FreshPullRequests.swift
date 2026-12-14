import Foundation

extension RemotePR {
    /// The PR as a freshly fetched conversation shows it.
    mutating func update(from conversation: PRConversation) {
        if !conversation.title.isEmpty { title = conversation.title }
        isDraft = conversation.isDraft
        section = GitHubClient.classify(
            isDraft: conversation.isDraft, reviewDecision: conversation.reviewDecision, checks: conversation.checksState)
        handled = handled && section == .changesRequested
        hasConflicts = conversation.mergeable == "CONFLICTING"
        checksFailed = conversation.checksFailing
        isBehind = conversation.mergeStateStatus == "BEHIND"
        updatedAt = max(updatedAt, conversation.updatedAt)
    }
}

extension AppStore {
    /// Shows a conversation's state in the PR list at once, e.g. after marking it ready; search lags by minutes.
    func noteConversation(_ conversation: PRConversation, for target: ReviewTarget) {
        guard !conversation.isIssue, conversation.state == "OPEN",
              let index = remotePRs.firstIndex(where: { $0.target == target }) else { return }
        freshConversations[remotePRs[index].id] = conversation
        var pr = remotePRs[index]
        pr.update(from: conversation)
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
