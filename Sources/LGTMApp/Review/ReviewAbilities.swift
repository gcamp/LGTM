import Foundation

/// What one review allows now, worked out one way for the menus, the review's page and the phone.
struct ReviewAbilities {
    enum Answer { case yes, no, unknown }

    var target: ReviewTarget
    /// The PR behind it: itself, or the draft a trial mirrors.
    var pullRequest: PullRequestRef?
    /// Its row; nil for a review opened from the inbox or a link.
    var subject: QuickActionSubject?
    /// Nil until GitHub answered.
    var conversation: PRConversation?
    /// What the opened review says of a PR that has no row.
    var isUnlistedDraft = false
    var isPublishing = false
    var quickActions: [QuickAction] = []
    var isBusy = false

    private var listed: RemotePR? { subject?.pullRequest }

    /// Unknown until the conversation loads: the Mac offers it meanwhile, as GitHub decides; the phone waits.
    var approve: Answer {
        guard case .pullRequest = target else { return .no }
        guard let conversation else { return .unknown }
        return conversation.canApprove ? .yes : .no
    }

    var publish: Bool { !isPublishing && (subject?.isPublishable ?? isUnlistedDraft) }

    /// Only the phone asks: the Mac also discards a PR, which forgets its unsent comments and can close it.
    var discardTrial: Bool {
        if case .trial? = subject { !isPublishing } else { false }
    }

    /// A listed PR, else an open PR its conversation says the viewer can merge, e.g. from the inbox.
    var mergePrompt: MergePrompt? {
        if let listed { return listed.offersMerge ? MergePrompt(repo: listed.repo, number: listed.number, title: listed.title) : nil }
        guard let pullRequest, let conversation, conversation.offersMerge else { return nil }
        return MergePrompt(repo: pullRequest.repo, number: pullRequest.number, title: conversation.title)
    }

    /// A PR that is ready merges at once instead.
    var autoMerge: Bool { mergePrompt != nil && listed?.section != .readyToMerge }

    var sendToGitHub: Bool {
        if case .pullRequest = target { true } else { false }
    }

    /// What is left to do on it, and so what the action bar shows.
    var work: ReviewWork { ReviewWork(conversation: conversation, handleable: listed?.section == .changesRequested) }

    /// The action bar's buttons. The Quick Actions menu offers more, such as deploying before CI passes.
    var suggestions: [QuickAction] { subject == nil || isBusy ? [] : work.suggestions }
}

extension RemotePR {
    var offersMerge: Bool { !isDraft && !hasConflicts }
}

extension PRConversation {
    var canApprove: Bool { !isIssue && state == "OPEN" && can.review && !viewerDidAuthor }
    var offersMerge: Bool { !isIssue && state == "OPEN" && !isDraft && can.merge && mergeable != "CONFLICTING" }
}

extension QuickActionSubject {
    /// A trial or a draft; an open, ready PR has nothing left to publish.
    var isPublishable: Bool {
        switch self {
        case .trial: true
        case .pullRequest(let pr): pr.isDraft
        }
    }
}

extension ReviewActions {
    func abilities(for model: ReviewModel) -> ReviewAbilities {
        var can = abilities(for: model.target)
        can.pullRequest = model.pullRequestRef
        can.conversation = model.conversation.conversation
        can.isUnlistedDraft = model.context?.pullRequest?.isDraft == true
        return can
    }

    /// What its row alone says, for a review that isn't loaded.
    func abilities(for target: ReviewTarget) -> ReviewAbilities {
        let subject = store.quickActionSubject(for: target)
        return ReviewAbilities(
            target: target, pullRequest: subject?.pullRequest?.ref, subject: subject, isPublishing: isPublishing(anyOf: [target]),
            quickActions: subject.map(quickActions.available) ?? [], isBusy: quickActions.isBusy(target))
    }
}
