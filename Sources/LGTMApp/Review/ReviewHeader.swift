import Foundation

/// The title, description and metadata above a review, for the window's page and the copy the phone gets.
@MainActor
struct ReviewHeader {
    let model: ReviewModel
    let store: AppStore
    let hub: ReviewHub
    var inboxItem: InboxItem? = nil

    var header: DiffHeader? {
        guard let context = model.context else { return conversationHeader }
        let editsGitHub = model.editsTitleOnGitHub
        return DiffHeader(
            key: model.target.storageKey, title: context.title, body: context.body, meta: metadata(context), notes: context.notes,
            editNote: context.trial == nil && !editsGitHub ? "Kept in \(AppName.display) and applied to the PR when you publish." : nil,
            number: pullRequestPage(context).map { "#\($0.number)" }, numberURL: pullRequestPage(context)?.url.absoluteString,
            state: headerState(context),
            editable: model.conversation.conversation.map { inboxItem == nil ? $0.can.update || !editsGitHub : $0.can.update && editsGitHub },
            hasConversation: model.pullRequestRef != nil, stack: hub.stackDocument(of: model.target))
    }

    /// Until the context resolves, which takes a request, what the conversation knows; nothing in it can be edited yet.
    private var conversationHeader: DiffHeader? {
        guard let conversation = model.conversation.conversation, let ref = model.pullRequestRef else { return nil }
        var meta: [DiffHeader.Item] = [.init(text: ref.repo, url: "https://github.com/\(ref.repo)")]
        if let head = conversation.headRef, let base = conversation.baseRef {
            meta.append(.init(text: "\(head) → \(base)", copy: head))
        }
        if let author = conversation.author { meta.append(.init(text: author.login, avatar: author.avatarURL)) }
        return DiffHeader(
            key: model.target.storageKey, title: conversation.title, body: conversation.body, meta: meta, number: "#\(ref.number)",
            numberURL: conversation.url, state: InboxThreadHeader.state(of: conversation), editable: false, hasConversation: true,
            stack: hub.stackDocument(of: model.target))
    }

    /// The PR on GitHub: the review's own, or the draft a trial mirrors.
    private func pullRequestPage(_ context: ReviewContext) -> (number: Int, url: URL)? {
        if let pullRequest = context.pullRequest { return (pullRequest.number, pullRequest.url) }
        guard let draft = context.trial?.draftPullRequest,
              let url = URL(string: "https://github.com/\(draft.repo)/pull/\(draft.number)") else { return nil }
        return (draft.number, url)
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
            let repoPage = pullRequest.url.deletingLastPathComponent().deletingLastPathComponent()
            items.append(.init(text: pullRequest.repo, url: repoPage.absoluteString))
        } else if let repoPath = context.repoPath {
            let repo = context.trial?.draftRepo
            items.append(.init(text: URL(fileURLWithPath: repoPath).lastPathComponent, url: repo.map { "https://github.com/\($0)" },
                               hover: repo))
        }
        items.append(.init(text: "\(context.branch) → \(context.baseBranch)", copy: context.branch))
        if let author = model.conversation.conversation?.author {
            items.append(.init(text: author.login, avatar: author.avatarURL))
        }
        if let inboxItem {
            items.append(.init(text: inboxItem.reasonLabel))
        } else {
            if let priority = store.trial(model.target)?.priority { items.append(.init(text: "\(priority.title) priority")) }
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
