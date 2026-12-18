import Foundation

/// What the conversation shows is left to do on a PR, and the quick actions its action bar suggests for it.
struct ReviewWork: Equatable {
    var unresolvedThreads = 0
    var changesRequested = false
    var handleable = false
    var ciFailing = false
    var approved = false

    var needsReviewWork: Bool { unresolvedThreads > 0 || changesRequested || handleable }
    /// Deploying waits for CI to pass.
    var canDeploy: Bool { approved && !ciFailing }
    var isShown: Bool { needsReviewWork || ciFailing || canDeploy }

    /// In the bar's order, most pressing first.
    var suggestions: [QuickAction] {
        var actions: [QuickAction] = []
        if needsReviewWork { actions.append(.addressReviews) }
        if ciFailing { actions.append(.fixCI) }
        if canDeploy { actions.append(.deploy) }
        return actions
    }
}

extension ReviewWork {
    init(conversation: PRConversation?, handleable: Bool) {
        self.init(
            unresolvedThreads: conversation?.unresolvedThreads ?? 0, changesRequested: conversation?.hasChangesRequested == true,
            handleable: handleable, ciFailing: conversation?.checksFailing == true, approved: conversation?.isApprovedAndOpen == true)
    }
}

extension PRConversation {
    /// An open, ready PR its reviewers approved.
    var isApprovedAndOpen: Bool { !isIssue && state == "OPEN" && !isDraft && reviewDecision == "APPROVED" }
}

extension QuickAction {
    /// The action bar's button, and the Review menu's item for the action the bar suggests first.
    var suggestionTitle: String {
        self == .addressReviews ? "Address Review Comments with Claude" : "\(title) with Claude"
    }
}
