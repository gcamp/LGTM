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
    private let actions: ReviewActions
    private let issues: IssueConversations

    init(projects: ProjectStore, actions: ReviewActions, poller: PRPoller, inbox: InboxPoller, issues: IssueConversations) {
        self.projects = projects
        self.actions = actions
        store = actions.store
        hub = actions.hub
        quickActions = actions.quickActions
        self.poller = poller
        self.inbox = inbox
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
        switch action.kind {
        case .approve(let body):
            return try await approve(target(of: action), body: body, at: action.headSha)
        case .merge(let auto):
            return try await merge(target(of: action), auto: auto, expecting: action.headSha)
        case .conversation(let request):
            if let issue = issue(of: action) { return try await converse(on: issue, request) }
            return try await converse(target(of: action), request, at: action.headSha)
        case .sendReview(let comments, let overall, let toGitHub):
            return try await sendReview(target(of: action), comments: comments, overall: overall, toGitHub: toGitHub, at: action.headSha)
        case .reply(let thread, let text):
            return try await reply(target(of: action), thread: thread, text: text)
        case .snooze(let until):
            store.snooze([.review(try target(of: action))], wake: .until(until), note: nil)
            return Self.snoozed(until)
        case .unsnooze:
            store.unsnooze([.review(try target(of: action))])
            return "Unsnoozed."
        case .snoozeProject(let id, let until):
            guard let project = projects.project(id), !project.archived else { throw Stop.refused("The project was archived or deleted.") }
            store.snooze([.project(id)], wake: .until(until), note: nil)
            return Self.snoozed(until)
        case .unsnoozeProject(let id):
            store.unsnooze([.project(id)])
            return "Unsnoozed."
        case .setHandled(let handled):
            guard let pr = store.handleablePR(try target(of: action)) else { throw Stop.refused("It no longer has changes requested.") }
            store.setHandled(handled, for: pr)
            return handled ? "Marked as handled." : "No longer marked as handled."
        case .setMyTurn(let myTurn):
            guard let pr = store.markablePR(try target(of: action)) else { throw Stop.refused("It's no longer awaiting review.") }
            store.setMyTurn(myTurn, for: pr)
            return myTurn ? "Marked as my turn." : "No longer marked as my turn."
        case .quickAction(let raw):
            return try await startQuickAction(raw, on: target(of: action))
        case .markRead:
            if let issue = issue(of: action) { return markRead(issue) }
            return try markRead(target(of: action))
        case .publish:
            return try await publish(target(of: action), asIs: false)
        case .publishAsIs:
            return try await publish(target(of: action), asIs: true)
        case .discard(let deletingBranch):
            return try await discard(target(of: action), deletingBranch: deletingBranch)
        case .reviewer(let change):
            return try await changeReviewer(change, of: target(of: action))
        case .markDone(let thread):
            return await markDone(thread)
        case .createProject(let id, let members, let name):
            return try createProject(id, members: members, name: name)
        case .dismissSuggestion(let id):
            return try dismissSuggestion(id)
        case .group(let edit):
            return try change(edit)
        case .smartPublish(let request):
            return try await smartPublish(request)
        case .smartDeploy(let request):
            return try await smartDeploy(request)
        case .startThread(let request):
            return try await startThread(request)
        }
    }

    private static func snoozed(_ until: Date) -> String {
        "Snoozed until \(until.formatted(date: .abbreviated, time: .shortened))."
    }

    /// The inbox issue an action is about; it has no review.
    private func issue(of action: RemoteAction) -> PullRequestRef? {
        action.target == nil ? InboxSubject.issue(key: action.review) : nil
    }

    private func target(of action: RemoteAction) throws -> ReviewTarget {
        if let target = action.target { return Self.reviewTarget(target) }
        throw Stop.refused(issue(of: action) == nil ? "It doesn't name a review." : "Only a pull request or trial can do that.")
    }

    private func converse(on issue: PullRequestRef, _ request: RemoteAction.ConversationRequest) async throws -> String {
        let model = issues.model(for: issue)
        await model.load(.issue(issue))
        return try await converse(model, request, at: nil)
    }

    private func markRead(_ issue: PullRequestRef) -> String {
        let unread = store.inbox.filter { $0.unread && InboxSubject($0) == .issue(issue) }
        if !unread.isEmpty { inbox.markRead(unread) }
        return "Marked as read."
    }

    /// What showing the review in the window does: Claude's replies, its GitHub notifications and its snooze dot.
    private func markRead(_ target: ReviewTarget) throws -> String {
        try inbox.markRead(target)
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
        guard conversation.canApprove else {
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

    /// What the inspector's Reviewers section does: held on a trial or draft, else asked on GitHub right away.
    private func changeReviewer(_ change: ReviewerChange, of target: ReviewTarget) async throws -> String {
        let destination: ReviewerDestination
        let request: PullRequestRef?
        switch target {
        case .trial(let id):
            guard let trial = TrialStore.record(id) else { throw Stop.refused("It's no longer a trial.") }
            (destination, request) = (.trial(id), trial.draftPullRequest)
        case .pullRequest(let ref):
            let conversation = try await freshConversation(target).1
            guard conversation.can.update, ReviewerDestination.acceptsReviewers(conversation) else {
                throw Stop.refused("GitHub doesn't let you change this pull request's reviewers.")
            }
            (destination, request) = (conversation.isDraft ? .draft(ref) : .pullRequest(ref), ref)
        }
        let model = hub.model(for: target)
        let reviewers = model.reviewers
        reviewers.readHeld(target)
        let message: String
        switch change {
        case .add(let actor):
            let candidate = ReviewerCandidate(login: actor.login, avatarURL: actor.avatarURL, source: .search)
            await reviewers.add(candidate, to: destination, conversation: model.conversation)
            message = destination.holdsReviewers
                ? "\(actor.login) will be asked when it's published." : "Requested a review from \(actor.login)."
        case .remove(let login):
            await reviewers.remove(login, from: destination, ref: request, conversation: model.conversation)
            message = "\(login) is no longer asked to review."
        case .rerequest(let login):
            guard let request else { throw Stop.refused("Only a pull request can ask for another review.") }
            await reviewers.rerequest(login, on: request, conversation: model.conversation)
            message = "Asked \(login) to review again."
        }
        if let error = reviewers.errorMessage {
            reviewers.errorMessage = nil
            throw Stop.failed(error)
        }
        return message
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
    private func publish(_ target: ReviewTarget, asIs: Bool) async throws -> String {
        guard store.isPublishable(target) else { throw Stop.refused("It's no longer a trial or draft.") }
        guard !actions.isPublishing(anyOf: [target]) else { throw Stop.refused("It's already publishing.") }
        switch await actions.publishAlone(target, asIs: asIs) {
        case .published(let url, let warning): return warning ?? "Published \(url.absoluteString)."
        case .failed(let message): throw Stop.failed(message)
        }
    }

    /// The Mac's Discard, with its branch and worktree boxes both ticked or both clear.
    private func discard(_ target: ReviewTarget, deletingBranch: Bool) async throws -> String {
        guard let trial = store.trial(target) else { throw Stop.refused("It's no longer a trial.") }
        guard !actions.isPublishing(anyOf: [target]) else { throw Stop.refused("It's publishing.") }
        let options = deletingBranch ? Publishing.DiscardOptions.deletingBranch(of: trial) : Publishing.DiscardOptions()
        let model = hub.model(for: target)
        guard await actions.discard(target, options: options) else {
            throw Stop.failed(takeError(of: model) ?? "Couldn't discard it.")
        }
        return deletingBranch ? "Discarded, and deleted \(trial.branch)." : "Discarded. \(trial.branch) is still on the Mac."
    }

    // MARK: - Projects and groups

    private func createProject(_ id: String, members: [String], name: String) throws -> String {
        guard let suggestion = projects.suggestions.first(where: { $0.id == id }), Set(suggestion.members.map(\.key)) == Set(members) else {
            throw Stop.refused("The suggested project changed. Refresh and try again.")
        }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw Stop.refused("Enter a project name.") }
        guard projects.accept(suggestion, name: title) != nil else {
            throw Stop.failed(projects.lastError ?? "Couldn't create the project.")
        }
        return "Created \(title)."
    }

    private func dismissSuggestion(_ id: String) throws -> String {
        guard let suggestion = projects.suggestions.first(where: { $0.id == id }) else {
            throw Stop.refused("That project is no longer suggested.")
        }
        guard projects.dismiss(suggestion) else { throw Stop.failed(projects.lastError ?? "Couldn't dismiss the suggestion.") }
        return "Dismissed suggestion."
    }

    private func change(_ edit: RemoteAction.GroupEdit) throws -> String {
        do {
            switch edit {
            case .create(let id, let name, let members):
                try projects.createGroup(id: id, name: name, of: members.map(Self.reviewTarget))
                return "Created the group."
            case .add(let id, let members):
                try projects.add(members.map(Self.reviewTarget), toGroup: id)
                return "Added to the group."
            case .remove(let members):
                try projects.removeFromGroup(members.map(Self.reviewTarget))
                return "Removed from the group."
            case .rename(let id, let name):
                try projects.renameGroup(id, to: name)
                return "Renamed the group."
            case .ungroup(let id):
                try projects.ungroup(id)
                return "Ungrouped."
            }
        } catch let error as ReviewGroupError {
            throw Stop.refused(error.description)
        }
    }

    private func smartPublish(_ request: RemoteAction.SmartPublish) async throws -> String {
        guard let group = store.allProjects.reviewGroup(request.group) else { throw Stop.refused(ReviewGroupError.gone.description) }
        let targets = store.items(of: group).map(\.target)
        guard Set(targets) == Set(request.members.map(Self.reviewTarget)),
              Set(targets.filter(store.isPublishable)) == Set(request.publishing.map { Self.reviewTarget($0.target) }) else {
            throw Stop.refused("The group changed since you looked, so nothing was published.")
        }
        guard !actions.isPublishing(anyOf: targets) else { throw Stop.refused("It's already publishing.") }
        let problems = await actions.smartPublish(
            targets, goal: group.name, instructions: request.instructions, asIs: request.asIs == true).problems
        if !problems.isEmpty { throw Stop.failed(problems.joined(separator: "\n")) }
        return request.publishing.isEmpty ? "Claude is linking the PRs." : "Published. Claude is linking the PRs."
    }

    private func smartDeploy(_ request: RemoteAction.SmartDeploy) async throws -> String {
        guard let group = store.allProjects.reviewGroup(request.group) else { throw Stop.refused(ReviewGroupError.gone.description) }
        let targets = store.items(of: group).map(\.target)
        let ready = quickActions.deployable(targets, in: store).map(\.target)
        guard ready.count > 1, Set(ready) == Set(request.deploying.map { Self.reviewTarget($0.target) }) else {
            throw Stop.refused("What is ready in the group changed since you looked, so nothing was deployed.")
        }
        for target in ready {
            if let reason = try await deployBlocker(of: target) {
                throw Stop.refused("\(target.storageKey): \(reason), so nothing was deployed.")
            }
        }
        let problems = await quickActions.smartDeploy(targets, goal: group.name, instructions: request.instructions, store: store)
        if !problems.isEmpty { throw Stop.failed(problems.joined(separator: "\n")) }
        return "Claude is deploying \(ready.count) PRs."
    }

    // MARK: - Inbox and quick actions

    private func startThread(_ request: RemoteAction.StartThread) async throws -> String {
        guard let group = store.allProjects.groups.first(where: { $0.id == request.project }) else {
            throw Stop.refused("That project is gone.")
        }
        guard !request.instructions.allSatisfy(\.isWhitespace) else { throw Stop.refused("Say what Claude should do.") }
        guard let checkout = projects.threadCheckouts(for: group).checkout(at: request.checkout) else {
            throw Stop.refused("The Mac no longer has that repo's clone.")
        }
        try await quickActions.startThread(in: group, at: checkout, instructions: request.instructions)
        return "Claude started in \(checkout.name)."
    }

    private func markDone(_ thread: String) async -> String {
        guard let item = inbox.item(thread) else { return "Already done." }
        await inbox.markDone([item]).value
        return "Marked as done."
    }

    /// What keeps the Mac's action bar from suggesting Deploy, from a conversation fetched now.
    private func deployBlocker(of target: ReviewTarget) async throws -> String? {
        ReviewWork(conversation: try await freshConversation(target).1, handleable: false).deployBlocker
    }

    private func startQuickAction(_ raw: String, on target: ReviewTarget) async throws -> String {
        guard let action = QuickAction(rawValue: raw), RemotePublisher.phoneQuickActions.contains(action) || action == .deploy else {
            throw Stop.refused("That quick action runs only from the Mac.")
        }
        if action == .deploy, let reason = try await deployBlocker(of: target) {
            throw Stop.refused("\(reason), so it wasn't deployed.")
        }
        guard let subject = store.quickActionSubject(for: target) else { throw Stop.refused("It's no longer listed.") }
        do {
            try await quickActions.run(action, on: subject)
        } catch {
            throw Stop.failed(error.userMessage)
        }
        return "Started \(action.title)."
    }
}
