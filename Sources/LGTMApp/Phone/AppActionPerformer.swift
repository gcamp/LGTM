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
        if case .markDone(let thread) = action.kind { return await markDone(thread) }
        if case .group(let edit) = action.kind { return try change(edit) }
        if case .smartPublish(let request) = action.kind { return try await smartPublish(request) }
        if case .smartDeploy(let request) = action.kind { return try await smartDeploy(request) }
        if case .startThread(let request) = action.kind { return try await startThread(request) }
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
        case .setMyTurn(let myTurn):
            guard let pr = store.markablePR(target) else { throw Stop.refused("It's no longer awaiting review.") }
            store.setMyTurn(myTurn, for: pr)
            return myTurn ? "Marked as my turn." : "No longer marked as my turn."
        case .quickAction(let raw):
            return try await startQuickAction(raw, on: target)
        case .markRead:
            return try markRead(target)
        case .publish:
            return try await publish(target, asIs: false)
        case .publishAsIs:
            return try await publish(target, asIs: true)
        case .reviewer(let change):
            return try await changeReviewer(change, of: target)
        case .markDone, .createProject, .dismissSuggestion, .group, .smartPublish, .smartDeploy, .startThread:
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
        let model = hub.model(for: target)
        guard !model.isPublishing, !hub.publishing.contains(target) else { throw Stop.refused("It's already publishing.") }
        guard let (url, warning) = await model.publish(asIs: asIs), let context = model.context else {
            if let failure = model.cleanupFailure {
                model.cleanupFailure = nil
                throw Stop.failed("Claude couldn't clean it up, so nothing was published: \(failure)")
            }
            throw Stop.failed(takeError(of: model) ?? "It wasn't published.")
        }
        _ = hub.published(target, context: context, at: url)
        await poller.refresh()
        return warning ?? "Published \(url.absoluteString)."
    }

    // MARK: - Groups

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
        guard hub.publishing.isDisjoint(with: targets), !targets.contains(where: { hub.loadedModel(for: $0)?.isPublishing == true })
        else { throw Stop.refused("It's already publishing.") }
        let problems = await quickActions.smartPublish(
            targets, goal: group.name, instructions: request.instructions, asIs: request.asIs == true, hub: hub).problems
        await poller.refresh()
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
            if let reason = Self.notDeployable(ReviewWork(conversation: try await freshConversation(target).1, handleable: false)) {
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
    static func notDeployable(_ work: ReviewWork) -> String? {
        if work.conflicts { return "It has conflicts with its base" }
        if work.ciFailing { return "CI is failing" }
        if !work.approved { return "GitHub doesn't show it approved and open" }
        if !work.blockedBelow.isEmpty { return "\(PullRequestStack.blockedLabel(work.blockedBelow)) below it in its stack" }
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
