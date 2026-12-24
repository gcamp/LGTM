import Foundation

/// Runs phone actions through the same paths the window's buttons use: the conversation's mutations, the merge
/// sheet's model, the review's send, snooze, handled marks, the inbox and quick actions. An inbox issue, which has no
/// review, takes read marks and conversation requests.
@MainActor
final class AppActionPerformer: RemoteActionPerforming {
    private let projects: ProjectStore
    private let store: AppStore
    private let hub: ReviewHub
    private let poller: PRPoller
    private let inbox: InboxPoller
    private let quickActions: QuickActionRunner
    private let issues: IssueConversations

    init(
        store: AppStore, projects: ProjectStore, hub: ReviewHub, poller: PRPoller, inbox: InboxPoller, quickActions: QuickActionRunner,
        issues: IssueConversations
    ) {
        self.projects = projects
        self.store = store
        self.hub = hub
        self.poller = poller
        self.inbox = inbox
        self.quickActions = quickActions
        self.issues = issues
    }

    /// Why an action didn't run (`refused`) or went wrong (`failed`), for the phone.
    private enum Stop: Error {
        case refused(String)
        case failed(String)
    }

    func currentHead(of target: RemoteTarget) async -> String? {
        switch target {
        case .pullRequest(let repo, let number):
            return try? await MergeClient.fetch(repo: repo, number: number).headOid
        case .trial(let id):
            guard let trial = store.trial(id) else { return nil }
            return await DiffLoader.currentTip(of: ReviewContext.forTrial(trial))
        }
    }

    func perform(_ action: RemoteAction) async -> RemoteActionResult {
        do {
            let message = try await run(action)
            return RemoteActionResult(id: action.id, outcome: .done, message: message)
        } catch Stop.refused(let message) {
            return RemoteActionResult(id: action.id, outcome: .refused, message: message)
        } catch Stop.failed(let message) {
            return RemoteActionResult(id: action.id, outcome: .failed, message: message)
        } catch {
            return RemoteActionResult(id: action.id, outcome: .failed, message: error.userMessage)
        }
    }

    private func run(_ action: RemoteAction) async throws -> String {
        if case .changeGroup(let old, let new) = action.kind {
            guard projects.changeGroup(old, to: new) else {
                throw Stop.refused("Couldn't update the group. Refresh and check its members.")
            }
            return new == nil ? "Dissolved group." : "Saved group."
        }
        if case .publishGroup(let group, let heads, let instructions) = action.kind {
            return try await publishGroup(group, heads: heads, instructions: instructions)
        }
        if case .markDone(let thread) = action.kind { return await markDone(thread) }
        if case .createProject(let id, let members, let name) = action.kind {
            guard let suggestion = projects.suggestions.first(where: { $0.id == id }),
                  Set(suggestion.members.map(\.key)) == Set(members) else {
                throw Stop.refused("The suggested project changed. Refresh and try again.")
            }
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { throw Stop.refused("Enter a project name.") }
            guard projects.accept(suggestion, name: title) != nil else {
                throw Stop.failed(projects.lastError ?? "Couldn't create the project.")
            }
            return "Created \(title)."
        }
        if case .dismissSuggestion(let id) = action.kind {
            guard let suggestion = projects.suggestions.first(where: { $0.id == id }) else {
                throw Stop.refused("That project is no longer suggested.")
            }
            guard projects.dismiss(suggestion) else { throw Stop.failed(projects.lastError ?? "Couldn't dismiss the suggestion.") }
            return "Dismissed suggestion."
        }
        if action.target == nil, let issue = InboxSubject.issue(key: action.review) { return try await run(action.kind, on: issue) }
        guard let target = action.target.map(Self.reviewTarget) else { throw Stop.refused("It doesn't name a review.") }
        switch action.kind {
        case .approve(let body):
            return try await approve(target, body: body, at: action.headSha)
        case .merge(let auto):
            return try await merge(target, auto: auto, expecting: action.headSha)
        case .conversation(let request):
            return try await converse(target, request, at: action.headSha)
        case .sendReview(let comments, let overall, let toGitHub):
            return try await sendReview(target, comments: comments, overall: overall, toGitHub: toGitHub, at: action.headSha)
        case .reply(let thread, let text):
            return try await reply(target, thread: thread, text: text)
        case .snooze(let until):
            store.snooze([target], wake: .until(until), note: nil)
            return "Snoozed until \(until.formatted(date: .abbreviated, time: .shortened))."
        case .unsnooze:
            store.unsnooze([target])
            return "Unsnoozed."
        case .setHandled(let handled):
            guard let pr = store.listedPR(target) else { throw Stop.refused("It's no longer listed.") }
            store.setHandled(handled, for: pr)
            return handled ? "Marked as handled." : "No longer marked as handled."
        case .quickAction(let raw):
            return try await startQuickAction(raw, on: target)
        case .markRead:
            return try markRead(target)
        case .publish:
            return try await publish(target)
        case .markDone, .createProject, .dismissSuggestion, .changeGroup, .publishGroup:
            return ""
        }
    }

    private func run(_ kind: RemoteAction.Kind, on issue: PullRequestRef) async throws -> String {
        switch kind {
        case .markRead:
            let unread = store.inbox.filter { $0.unread && InboxSubject($0) == .issue(issue) }
            if !unread.isEmpty { inbox.markRead(unread) }
            return "Marked as read."
        case .conversation(let request):
            let model = issues.model(for: issue)
            await model.load(.issue(issue))
            return try await converse(model, request, at: nil)
        default:
            throw Stop.refused("Only a pull request or trial can do that.")
        }
    }

    /// What showing the review in the window does: Claude's replies, its GitHub notifications and its snooze dot.
    private func markRead(_ target: ReviewTarget) throws -> String {
        try store.replyStore.markRead(target)
        let unread = store.rowNotifications(target).filter(\.unread)
        if !unread.isEmpty { inbox.markRead(unread) }
        store.markSnoozeSeen(target)
        return "Marked as read."
    }

    static func reviewTarget(_ target: RemoteTarget) -> ReviewTarget {
        switch target {
        case .trial(let id): .trial(id)
        case .pullRequest(let repo, let number): .pullRequest(PullRequestRef(repo: repo, number: number))
        }
    }

    // MARK: - GitHub

    /// The review's model with a conversation fetched now, so abilities and state are current.
    private func freshConversation(_ target: ReviewTarget) async throws -> (ConversationModel, PRConversation) {
        guard case .pullRequest(let ref) = target else { throw Stop.refused("Only a pull request has a GitHub conversation.") }
        let model = hub.model(for: target).conversation
        await model.load(ref)
        return (model, try loaded(model))
    }

    private func loaded(_ model: ConversationModel) throws -> PRConversation {
        guard let conversation = model.conversation, !conversation.id.isEmpty else {
            throw Stop.failed(model.errorMessage ?? "Couldn't load the conversation from GitHub.")
        }
        return conversation
    }

    private func perform(_ mutations: [ConversationMutation], on model: ConversationModel) async throws {
        guard await model.perform(mutations) else {
            let message = model.actionError ?? "GitHub refused it."
            model.actionError = nil
            throw Stop.failed(message)
        }
    }

    private func approve(_ target: ReviewTarget, body: String, at head: String?) async throws -> String {
        let (model, conversation) = try await freshConversation(target)
        guard conversation.state == "OPEN", conversation.can.review, !conversation.viewerDidAuthor else {
            throw Stop.refused("GitHub doesn't let you approve this pull request.")
        }
        try await perform([.review(pullRequestId: conversation.id, event: .approve, body: body, commit: head)], on: model)
        return head.map { "Approved at \($0.prefix(7))." } ?? "Approved."
    }

    /// The merge sheet's model, fetched fresh and checked against the head the phone saw, with the sheet's defaults.
    private func merge(_ target: ReviewTarget, auto: Bool, expecting head: String?) async throws -> String {
        guard case .pullRequest(let ref) = target, let head else { throw Stop.refused("Only a pull request can be merged.") }
        let title = store.listedPR(target)?.title ?? ref.description
        let model = MergeModel(prompt: MergePrompt(repo: ref.repo, number: ref.number, title: title), cache: MergeInfoCache())
        await model.load()
        guard let info = model.info else {
            if case .failed(let message) = model.phase { throw Stop.failed(message) }
            throw Stop.failed("Couldn't load the merge settings from GitHub.")
        }
        if let moved = RemoteActionExecutor.moved(from: head, to: info.headOid) { throw Stop.refused(moved) }
        if auto ? !model.canAutoMerge : !model.canMerge {
            let blockers = info.assessment.blockers.filter(\.blocking).map(\.message)
            throw Stop.refused(blockers.first ?? (auto ? "Auto-merge isn't available for it." : "GitHub won't merge it now."))
        }
        await model.merge(auto: auto, store: store, poller: poller)
        switch model.phase {
        case .done(let message): return message
        case .failed(let message): throw Stop.failed(message)
        default: throw Stop.failed("The merge didn't finish.")
        }
    }

    private func converse(_ target: ReviewTarget, _ request: RemoteAction.ConversationRequest, at head: String?) async throws -> String {
        try await converse(try await freshConversation(target).0, request, at: head)
    }

    private func converse(_ model: ConversationModel, _ request: RemoteAction.ConversationRequest, at head: String?) async throws -> String {
        let conversation = try loaded(model)
        let page = ConversationRequest(
            action: request.action, token: nil, id: request.id, kind: request.kind, body: request.body, content: request.content,
            event: request.event, reason: request.reason)
        guard let mutations = page.mutations(for: conversation) else { throw Stop.refused("GitHub doesn't let you do that here.") }
        try await perform(mutations.map { Self.pinned($0, to: head) }, on: model)
        return "Done on GitHub."
    }

    /// A review the phone sends is pinned to the head it showed; other mutations are as the page asked.
    static func pinned(_ mutation: ConversationMutation, to head: String?) -> ConversationMutation {
        guard let head else { return mutation }
        switch mutation {
        case .review(let id, let event, let body, nil): return .review(pullRequestId: id, event: event, body: body, commit: head)
        case .submitReview(let id, let event, let body, let threads, nil):
            return .submitReview(pullRequestId: id, event: event, body: body, threads: threads, commit: head)
        default: return mutation
        }
    }

    // MARK: - Reviews

    /// The review's model with its context and diff loaded, as sending needs.
    private func loadedReview(_ target: ReviewTarget) async throws -> ReviewModel {
        let model = hub.model(for: target)
        if model.context == nil || model.diff == nil { await model.load() }
        guard model.context != nil else { throw Stop.failed(takeError(of: model) ?? "Couldn't load the review.") }
        return model
    }

    /// Claude may only answer on someone else's PR, which the Mac can't tell until the conversation loaded.
    private func loadAuthor(of model: ReviewModel) async throws {
        guard case .pullRequest(let ref) = model.target, model.conversation.conversation == nil else { return }
        await model.conversation.load(ref)
        _ = try loaded(model.conversation)
    }

    /// Reads the model's error for the phone and clears it, so it doesn't also come up as an alert on the Mac.
    private func takeError(of model: ReviewModel) -> String? {
        defer { model.errorMessage = nil }
        return model.errorMessage
    }

    private func sendReview(
        _ target: ReviewTarget, comments: [JSONValue], overall: String, toGitHub: Bool, at head: String?
    ) async throws -> String {
        let model = try await loadedReview(target)
        let fromPhone = try comments.map { try $0.decode(ReviewComment.self) }
        model.updateComments(Self.merged(phone: fromPhone, mac: model.comments))
        let note = overall.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty { model.updateOverallComment(note) }
        if toGitHub {
            guard model.canSubmitToGitHub else { throw Stop.refused("Only a pull request takes a review on GitHub.") }
            guard await model.submitGitHubReview(event: .comment, commit: head) else {
                throw Stop.failed(takeError(of: model) ?? "GitHub refused the review.")
            }
            return model.statusMessage ?? "Submitted your review on GitHub."
        }
        try await loadAuthor(of: model)
        guard await model.sendReview() else {
            throw Stop.failed(takeError(of: model) ?? model.draft.delivery?.failure ?? "Claude couldn't be reached; it waits on the Mac.")
        }
        return "Sent to \(model.draft.delivery?.sessionName ?? "Claude")."
    }

    /// The phone's comments in its order, then any the Mac has that the phone never saw, such as ones typed there since.
    static func merged(phone: [ReviewComment], mac: [ReviewComment]) -> [ReviewComment] {
        let ids = Set(phone.map(\.id))
        return phone + mac.filter { !ids.contains($0.id) }
    }

    private func reply(_ target: ReviewTarget, thread: String, text: String) async throws -> String {
        let model = try await loadedReview(target)
        try await loadAuthor(of: model)
        let before = model.draft.followUps.count
        model.addFollowUp(to: thread, text: text, sendNow: false)
        guard model.draft.followUps.count > before else { throw Stop.refused("That thread is gone.") }
        await model.sendFollowUps(on: thread)
        if let delivery = model.draft.delivery, delivery.route == .clipboard, delivery.failedReplyThreadID == thread {
            throw Stop.failed(delivery.failure ?? "Claude couldn't be reached; the reply waits on the Mac.")
        }
        if let error = takeError(of: model) { throw Stop.failed(error) }
        return "Sent to \(model.draft.delivery?.sessionName ?? "Claude")."
    }

    /// What the window's Publish button does: pushes a trial and opens its PR, or marks a draft ready.
    private func publishGroup(_ group: ReviewGroup, heads: [String: String], instructions: String) async throws -> String {
        let items = store.sidebar.items.filter { group.members.contains($0.member.key) }
        guard projects.reviewGroups.contains(group), items.count == group.members.count, items.count >= 2 else {
            throw Stop.refused("The group changed or some reviews aren't listed. Refresh and try again.")
        }
        for item in items {
            let remote: RemoteTarget
            switch item {
            case .trial(let trial): remote = .trial(trial.id)
            case .pullRequest(let pr): remote = .pullRequest(repo: pr.repo, number: pr.number)
            }
            guard let expected = heads[item.member.key], let current = await currentHead(of: remote),
                  RemoteActionExecutor.moved(from: expected, to: current, verb: "published") == nil else {
                throw Stop.refused("Couldn't verify the current head of \(item.title). Refresh before publishing.")
            }
        }
        let targets = items.map(\.target)
        guard projects.reviewGroups.contains(group), targets.allSatisfy(store.isPublishable),
              hub.publishing.isDisjoint(with: targets), !targets.contains(where: { hub.loadedModel(for: $0)?.isPublishing == true }) else {
            throw Stop.refused("The group is no longer ready to publish.")
        }
        let problems = await quickActions.smartPublish(targets, instructions: instructions, hub: hub, group: group)
        Task { await poller.refresh() }
        if !problems.isEmpty { throw Stop.failed(problems.joined(separator: "\n")) }
        return "Published \(group.name)."
    }

    private func publish(_ target: ReviewTarget) async throws -> String {
        guard store.isPublishable(target) else { throw Stop.refused("It's no longer a trial or draft.") }
        let model = hub.model(for: target)
        guard !model.isPublishing, !hub.publishing.contains(target) else { throw Stop.refused("It's already publishing.") }
        guard let (url, warning) = await model.publish(), let context = model.context else {
            throw Stop.failed(takeError(of: model) ?? "It wasn't published.")
        }
        _ = hub.published(target, context: context, at: url)
        await poller.refresh()
        return warning ?? "Published \(url.absoluteString)."
    }

    // MARK: - Inbox and quick actions

    private func markDone(_ thread: String) async -> String {
        guard let item = inbox.item(thread) else { return "Already done." }
        await inbox.markDone([item]).value
        return "Marked as done."
    }

    /// What keeps the Mac's action bar from suggesting Deploy, from a conversation fetched now.
    static func notDeployable(_ work: ReviewWork) -> String? {
        if work.conflicts { return "It has conflicts with its base" }
        if work.ciFailing { return "CI is failing" }
        if !work.approved { return "GitHub doesn't show it approved and open" }
        return nil
    }

    private func startQuickAction(_ raw: String, on target: ReviewTarget) async throws -> String {
        guard let action = QuickAction(rawValue: raw), RemotePublisher.phoneQuickActions.contains(action) || action == .deploy else {
            throw Stop.refused("That quick action runs only from the Mac.")
        }
        if action == .deploy, let reason = Self.notDeployable(ReviewWork(conversation: try await freshConversation(target).1, handleable: false)) {
            throw Stop.refused("\(reason), so it wasn't deployed.")
        }
        guard let subject = store.quickActionSubject(for: target) else { throw Stop.refused("It's no longer listed.") }
        do {
            let plan = try await quickActions.prepare(action, on: subject)
            _ = try await quickActions.start(plan, prompt: plan.prompt.text())
        } catch {
            throw Stop.failed(error.userMessage)
        }
        return "Started \(action.title)."
    }
}
