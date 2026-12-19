import Foundation

/// The title, description and metadata above a review, for the window's page and the copy the phone gets.
@MainActor
struct ReviewHeader {
    let model: ReviewModel
    let store: AppStore
    let hub: ReviewHub
    var inboxItem: InboxItem? = nil

    var header: DiffHeader? {
        guard let context = model.context else { return nil }
        let editsGitHub = model.editsTitleOnGitHub
        return DiffHeader(
            key: model.target.storageKey, title: context.title, body: context.body, meta: metadata(context),
            editNote: context.trial == nil && !editsGitHub ? "Kept in \(AppName.display) and applied to the PR when you publish." : nil,
            number: context.pullRequest.map { "#\($0.number)" }, state: headerState(context),
            editable: model.conversation.conversation.map { inboxItem == nil ? $0.can.update || !editsGitHub : $0.can.update && editsGitHub },
            hasConversation: model.pullRequestRef != nil)
    }

    /// The conversation knows merged and closed; before it loads, the context's draft flag decides.
    private func headerState(_ context: ReviewContext) -> String {
        guard let pullRequest = context.pullRequest else { return "trial" }
        switch model.conversation.conversation?.state {
        case "MERGED": return "merged"
        case "CLOSED": return "closed"
        default: return (model.conversation.conversation?.isDraft ?? pullRequest.isDraft) ? "draft" : "open"
        }
    }

    private func metadata(_ context: ReviewContext) -> [DiffHeader.Item] {
        var items: [DiffHeader.Item] = []
        if let pullRequest = context.pullRequest {
            items.append(.init(text: pullRequest.repo, url: pullRequest.url.absoluteString))
        } else if let repoPath = context.repoPath {
            items.append(.init(text: URL(fileURLWithPath: repoPath).lastPathComponent))
        }
        items.append(.init(text: "\(context.branch) → \(context.baseBranch)", copy: context.branch))
        if let author = model.conversation.conversation?.author {
            items.append(.init(text: author.login, avatar: author.avatarURL))
        }
        if let inboxItem {
            items.append(.init(text: inboxItem.reasonLabel))
        } else {
            if let age = age(of: context) { items.append(.init(text: age)) }
            items.append(store.snoozeHeaderItem(for: model.target))
        }
        if let project = store.project(for: model.target) {
            items.append(.init(text: "Project: \(project.name)", linkTitle: "Notes", linkAction: "open-project", minor: true))
        }
        items.append(sessionItem(context))
        return items
    }

    /// The session the last send reached counts as the review's session, e.g. one LGTM started.
    private func sessionItem(_ context: ReviewContext) -> DiffHeader.Item {
        var context = context
        if let sessionId = model.deliverySessionId { context.sessionId = sessionId }
        if let session = hub.liveSession(for: context) {
            let activity = session.status.map { " (\($0))" } ?? ""
            return .init(text: "Claude session \(session.displayName)\(activity)", tone: "live", minor: true)
        }
        return .init(text: context.sessionId == nil ? "No Claude session" : "Claude session not running", minor: true)
    }

    private func age(of context: ReviewContext) -> String? {
        if let trial = context.trial { return "created \(trial.createdAt.formatted(.relative(presentation: .named)))" }
        guard let pullRequest = context.pullRequest,
              let remote = store.listedPR(.pullRequest(pullRequest.ref))
        else { return nil }
        return "updated \(remote.updatedAt.formatted(.relative(presentation: .named)))"
    }
}
