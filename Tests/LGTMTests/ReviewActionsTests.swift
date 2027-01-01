import Foundation
import Testing
import LGTMSync
@testable import LGTMApp

/// What a review allows and what running it does, whichever device asked.
@MainActor
struct ReviewActionsTests {
    private let db: Database
    private let store: AppStore
    private let projects: ProjectStore
    private let actions: ReviewActions
    /// Listed but never saved, so publishing it fails before it reaches git or GitHub.
    private let trial = LocalTrial(
        id: "unsaved-\(UUID().uuidString)", repoPath: "/r", worktreePath: "/r", branch: "b", baseRef: "origin/main", title: "T", body: "",
        createdAt: TestDatabase.date)

    init() throws {
        db = try TestDatabase.make()
        store = AppStore(db: db)
        projects = ProjectStore(store: store, db: db)
        actions = .offline(ReviewHub(store: store), QuickActionRunner(projects: projects, db: db))
        store.localTrials = [trial]
    }

    private func performer() -> AppActionPerformer {
        AppActionPerformer(
            projects: projects, actions: actions, poller: PRPoller(store: store), inbox: InboxPoller(store: store), issues: IssueConversations())
    }

    // MARK: - Publishing

    /// The main actor runs these in the order they start, so both others ask before the first can finish.
    @Test func aReviewAlreadyPublishingIsNotPublishedAgain() async throws {
        let (actions, performer, target) = (actions, performer(), ReviewTarget.trial(trial.id))
        let action = RemoteAction(review: target.storageKey, target: .trial(trial.id), headSha: nil, kind: .publishAsIs)
        let first = Task { await actions.publish([target], asIs: true) }
        let fromCLI = Task { await actions.publishAlone(target, asIs: true) }
        let fromPhone = Task { await performer.perform(action) }

        guard case .failed(let message) = await fromCLI.value else {
            Issue.record("It published twice")
            return
        }
        #expect(message.contains("already publishing"))
        let result = await fromPhone.value
        #expect(result.outcome == .refused && result.message == "It's already publishing.")

        #expect(await first.value.problems.count == 1)
        #expect(!actions.isPublishing(anyOf: [target]))
    }

    private func trial(_ id: String, base: String = "origin/main", session: String? = nil) -> LocalTrial {
        LocalTrial(
            id: "\(trial.id)-\(id)", repoPath: "/r", worktreePath: "/r", branch: "b-\(id)", baseRef: base, title: id, body: "",
            sessionId: session, createdAt: TestDatabase.date)
    }

    @Test func publishIsOfferedOnSeveralReviewsOnlyWhenAllCanGoOut() async {
        let navigation = actions.hub.navigation
        let trials = ["a", "b"].map { trial($0) }
        let (a, b) = (ReviewTarget.trial(trials[0].id), ReviewTarget.trial(trials[1].id))
        let (draft, open) = (pr(.draft), pr(.awaitingReview, number: 2))
        store.localTrials = trials
        store.remotePRs = [draft, open]
        navigation.sidebarOrder = [b, open.target, draft.target, a]
        let all: Set<SidebarSelection> = [.review(a), .review(b), .review(draft.target)]
        navigation.selectedItems = all
        #expect(actions.publishableSelection == [b, draft.target, a])
        for other in [SidebarSelection.review(open.target), .project("p"), .inbox("1")] {
            navigation.selectedItems = all.union([other])
            #expect(actions.publishableSelection.isEmpty)
        }
        navigation.selectedItems = [.review(a)]
        #expect(actions.publishableSelection.isEmpty)

        // One of them is already going out, until it fails.
        navigation.selectedItems = all
        let publish = Task { await actions.publish([a], asIs: true) }
        let during = Task { actions.publishableSelection }
        #expect(await during.value.isEmpty)
        _ = await publish.value
        #expect(actions.publishableSelection.count == 3)
    }

    @Test func aFailedPublishNamesEachReviewFromTheBottomAndLeavesTheRestAlone() async {
        let trials = [trial("top", base: "b-base"), trial("alone"), trial("base")]
        let targets = trials.map { ReviewTarget.trial($0.id) }
        store.localTrials = trials
        actions.hub.navigation.sidebarOrder = targets
        actions.hub.navigation.selection = targets[0]
        let outcome = await actions.publish(targets.reversed(), asIs: true)
        #expect(outcome.published.isEmpty && outcome.uncleaned.isEmpty)
        #expect(outcome.problems.map { $0.prefix { $0 != ":" } } == ["alone", "base", "top"])
        #expect(actions.publishing.isEmpty && actions.hub.navigation.selection == targets[0])
        // Whoever asked shows why, so no alert waits on the review itself.
        #expect(targets.allSatisfy { actions.hub.model(for: $0).errorMessage == nil })
    }

    @Test func smartPublishLinksNothingWithFewerThanTwoPRs() async {
        store.remotePRs = [pr(.awaitingReview)]
        let result = await actions.smartPublish([.trial(trial.id), store.remotePRs[0].target], instructions: "", asIs: true)
        #expect(result.problems.count == 2 && result.problems.first?.hasPrefix("T: ") == true)
        #expect(result.problems.last?.contains("fewer than two PRs") == true)
        #expect(!result.canRunAsIs && actions.quickActions.runs.isEmpty && actions.publishing.isEmpty)
    }

    // MARK: - Running

    @Test func aQuickActionThePhoneStartsHoldsTheReviewUntilItFails() async throws {
        let (runner, target, subject) = (actions.quickActions, ReviewTarget.trial(trial.id), QuickActionSubject.trial(trial))
        let first = Task { try await runner.run(.custom, on: subject) }
        let second = Task { () -> (busy: Bool, message: String?) in
            let busy = runner.isBusy(target)
            do { try await runner.run(.custom, on: subject) } catch { return (busy, error.userMessage) }
            return (busy, nil)
        }
        let refused = await second.value
        #expect(refused.busy && refused.message?.contains("already running") == true)
        // Its clone doesn't exist. The phone shows why, so no banner stays on the Mac.
        await #expect(throws: (any Error).self) { try await first.value }
        #expect(!runner.isBusy(target) && runner.launches[target] == nil && runner.runs.isEmpty)
    }

    @Test func thePhoneMarksHandledOnlyWhatTheMacWould() async {
        store.remotePRs = [pr(.awaitingReview)]
        let result = await performer().perform(
            RemoteAction(review: "", target: .pullRequest(repo: "o/r", number: 1), headSha: nil, kind: .setHandled(true)))
        #expect(result.outcome == .refused && result.message == "It no longer has changes requested.")
    }

    /// An inbox issue names no review either, but has a key.
    @Test(arguments: [
        .approve(body: ""), .merge(auto: false), .sendReview(comments: [], overall: "", toGitHub: false), .reply(thread: "overall", text: "Hi"),
        .snooze(until: .distantFuture), .unsnooze, .setHandled(true), .setMyTurn(true), .quickAction("fixCI"), .publish, .publishAsIs,
        .discard(deletingBranch: false),
        .reviewer(.remove("alice")),
    ] as [RemoteAction.Kind])
    func onlyAReviewTakesAReviewsActions(kind: RemoteAction.Kind) async {
        for (key, message) in [("", "It doesn't name a review."), ("inbox:issue:o/r#7", "Only a pull request or trial can do that.")] {
            let result = await performer().perform(RemoteAction(review: key, target: nil, headSha: "abc", kind: kind))
            #expect(result.outcome == .refused && result.message == message)
        }
    }

    @Test func anInboxIssueIsMarkedReadButNothingUnnamedIs() async {
        let issue = await performer().perform(RemoteAction(review: "inbox:issue:o/r#7", target: nil, headSha: nil, kind: .markRead))
        #expect(issue.outcome == .done)
        let unnamed = await performer().perform(RemoteAction(review: "", target: nil, headSha: nil, kind: .markRead))
        #expect(unnamed.outcome == .refused)
    }

    @Test func thePhoneHearsWhyAnActionNoLongerApplies() async {
        store.remotePRs = [pr(.changesRequested)]
        let (listed, gone) = (RemoteTarget.pullRequest(repo: "o/r", number: 1), RemoteTarget.pullRequest(repo: "o/r", number: 9))
        let cases: [(RemoteTarget?, RemoteAction.Kind, String)] = [
            (listed, .publish, "no longer a trial or draft"), (gone, .publishAsIs, "no longer a trial or draft"),
            (listed, .discard(deletingBranch: true), "no longer a trial"), (.trial("gone"), .discard(deletingBranch: false), "no longer a trial"),
            (listed, .setMyTurn(true), "no longer awaiting review"), (gone, .setHandled(false), "no longer has changes requested"),
            (gone, .quickAction("fixCI"), "no longer listed"), (listed, .quickAction("custom"), "only from the Mac"),
            (.trial(trial.id), .quickAction("deploy"), "Only a pull request"), (.trial(trial.id), .approve(body: ""), "Only a pull request"),
            (.trial(trial.id), .merge(auto: true), "Only a pull request can be merged"), (listed, .merge(auto: false), "can be merged"),
            (nil, .dismissSuggestion(id: "gone"), "no longer suggested"),
            (nil, .createProject(suggestion: "gone", members: [], name: "P"), "suggested project changed"),
        ]
        for (target, kind, message) in cases {
            let result = await performer().perform(RemoteAction(review: "", target: target, headSha: nil, kind: kind))
            #expect(result.outcome == .refused && result.message.contains(message), "\(kind)")
        }
        #expect(actions.quickActions.launches.isEmpty && actions.publishing.isEmpty)
    }

    @Test func thePhoneSnoozesAProject() async throws {
        let id = try #require(projects.create(name: "P", members: []))
        let publisher = RemotePublisher(projects: projects, actions: actions, issues: IssueConversations())
        let until = Date(timeIntervalSince1970: 1_900_000_000)
        func run(_ kind: RemoteAction.Kind) async throws -> RemoteActionResult.Outcome {
            let action = try JSONDecoder().decode(
                RemoteAction.self, from: JSONEncoder().encode(RemoteAction(review: "", target: nil, headSha: nil, kind: kind)))
            return await performer().perform(action).outcome
        }
        func section() throws -> RemoteIndex.Section { try #require(publisher.index(documents: [:]).sections.first { $0.projectID == id }) }

        #expect(try section().isSnoozed == false && section().canSnooze)
        #expect(try await run(.snoozeProject(id: id, until: until)) == .done)
        #expect(try section().isSnoozed == true && section().snoozedUntil == until && store.snoozedProjects == [id])
        #expect(try await run(.unsnoozeProject(id: id)) == .done)
        #expect(try section().isSnoozed == false && store.snoozes.isEmpty)
        projects.setArchived(id, true)
        #expect(try !section().canSnooze)
        for project in [id, "gone"] { #expect(try await run(.snoozeProject(id: project, until: until)) == .refused) }
        #expect(store.snoozes.isEmpty)
    }

    /// A repo with `feature` in a worktree of its own, registered as a trial the Mac lists but never loaded.
    private func discardable() async throws -> LocalTrial {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lgtm-discard-\(UUID().uuidString)")
        let (repo, worktree) = (root.appendingPathComponent("repo").path, root.appendingPathComponent("feature").path)
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try await Shell.run(["git", "init", "-q", "-b", "main"], in: repo)
        try await Shell.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base"], in: repo)
        try await Shell.run(["git", "worktree", "add", "-q", "-b", "feature", worktree], in: repo)
        let trial = LocalTrial(
            id: "discard-\(UUID().uuidString)", repoPath: repo, worktreePath: worktree, branch: "feature", baseRef: "main", title: "T",
            body: "", createdAt: TestDatabase.date)
        try TrialStore.save(trial)
        store.localTrials = [trial]
        return trial
    }

    private func discard(_ trial: LocalTrial, deletingBranch: Bool) async throws -> RemoteActionResult {
        let action = RemoteAction(
            review: ReviewTarget.trial(trial.id).storageKey, target: .trial(trial.id), headSha: nil, kind: .discard(deletingBranch: deletingBranch))
        return await performer().perform(try JSONDecoder().decode(RemoteAction.self, from: JSONEncoder().encode(action)))
    }

    @Test(arguments: [true, false]) func thePhoneDiscardsATrialWithOrWithoutItsBranch(deletingBranch: Bool) async throws {
        let trial = try await discardable()
        let index = RemotePublisher(projects: projects, actions: actions, issues: IssueConversations()).index(documents: [:])
        #expect(index.item(key: ReviewTarget.trial(trial.id).storageKey)?.can.discard == true)
        #expect(try await discard(trial, deletingBranch: deletingBranch).outcome == .done)
        #expect(TrialStore.record(trial.id) == nil && store.localTrials.isEmpty)
        #expect(await TrialStore.branchExists(for: trial) == !deletingBranch)
        #expect(FileManager.default.fileExists(atPath: trial.worktreePath) == !deletingBranch)
    }

    @Test func aDiscardThatWouldLoseUncommittedWorkFailsAndKeepsTheTrial() async throws {
        let trial = try await discardable()
        let file = URL(fileURLWithPath: trial.worktreePath).appendingPathComponent("new.txt")
        try Data("unsaved".utf8).write(to: file)
        #expect(try await discard(trial, deletingBranch: true).outcome == .failed)
        #expect(TrialStore.record(trial.id) != nil && FileManager.default.fileExists(atPath: file.path))
        #expect(await TrialStore.branchExists(for: trial))
        // The phone shows why, so no alert waits on the review itself.
        #expect(actions.hub.model(for: .trial(trial.id)).errorMessage == nil)
        try TrialStore.delete(trial.id)
    }

    @Test func aSuggestedProjectNeedsAName() async throws {
        store.localTrials = ["a", "b"].map { trial($0, session: "s") }
        let suggestion = try #require(projects.suggestions.first)
        let result = await performer().perform(RemoteAction(
            review: "", target: nil, headSha: nil,
            kind: .createProject(suggestion: suggestion.id, members: suggestion.members.map(\.key), name: " \n")))
        #expect(result.outcome == .refused && result.message == "Enter a project name.")
        #expect(store.projects.isEmpty && projects.suggestions == [suggestion])
    }

    // MARK: - What a review allows

    private func conversation(checks: String?, decision: String? = "APPROVED", mergeable: String = "MERGEABLE") -> PRConversation {
        var conversation = PRConversation(
            url: "https://github.com/o/r/pull/1", updatedAt: TestDatabase.date, viewer: "me", state: "OPEN", isDraft: false,
            mergeable: mergeable, reviewDecision: decision)
        conversation.checksState = checks
        return conversation
    }

    private func pr(_ section: PRSection, repo: String = "o/r", number: Int = 1) -> RemotePR {
        RemotePR(
            repo: repo, number: number, title: "PR", url: URL(string: "https://github.com/\(repo)/pull/\(number)")!, headRef: "b",
            isDraft: section == .draft, section: section, updatedAt: TestDatabase.date)
    }

    @Test(arguments: [nil, "SUCCESS", "PENDING", "EXPECTED", "FAILURE", "ERROR"], ["MERGEABLE", "CONFLICTING"])
    func theListAndThePageAgreeOnWhatCanDeploy(checks: String?, mergeable: String) {
        for decision in ["APPROVED", "CHANGES_REQUESTED", "REVIEW_REQUIRED"] {
            let conversation = conversation(checks: checks, decision: decision, mergeable: mergeable)
            var listed = pr(.awaitingReview)
            listed.update(from: conversation)
            #expect(ReviewWork(conversation: conversation, handleable: false).canDeploy == listed.isReadyToDeploy)
        }
    }

    @Test func approvingIsUnknownUntilTheConversationLoads() {
        let ref = PullRequestRef(repo: "o/r", number: 1)
        var can = ReviewAbilities(target: .pullRequest(ref), pullRequest: ref)
        #expect(can.approve == .unknown && can.mergePrompt == nil && !can.publish)
        var conversation = conversation(checks: nil)
        can.conversation = conversation
        #expect(can.approve == .no)
        conversation.can.review = true
        conversation.can.merge = true
        can.conversation = conversation
        #expect(can.approve == .yes && can.mergePrompt?.number == 1)
        conversation.state = "MERGED"
        can.conversation = conversation
        #expect(can.approve == .no && can.mergePrompt == nil)
        #expect(ReviewAbilities(target: .trial("t")).approve == .no)
    }

    @Test func theRowDecidesWhatPublishesOverWhatThePageLoaded() {
        var can = ReviewAbilities(target: pr(.draft).target, subject: .pullRequest(pr(.draft)))
        #expect(can.publish)
        can.isPublishing = true
        #expect(!can.publish)
        // Marked ready on GitHub since the page loaded.
        can = ReviewAbilities(target: pr(.draft).target, subject: .pullRequest(pr(.awaitingReview)), isUnlistedDraft: true)
        #expect(!can.publish)
        can.subject = nil
        #expect(can.publish)
    }

    @Test func mergingFollowsTheRowAndOnlyWithoutOneTheConversation() {
        var open = conversation(checks: "SUCCESS")
        open.can.merge = true
        open.title = "On GitHub"
        var can = ReviewAbilities(target: pr(.awaitingReview).target, pullRequest: pr(.awaitingReview).ref, conversation: open)
        #expect(can.mergePrompt?.title == "On GitHub" && can.autoMerge)
        var (closed, draft, readOnly, conflicting, issue) = (open, open, open, open, open)
        closed.state = "CLOSED"
        draft.isDraft = true
        readOnly.can.merge = false
        conflicting.mergeable = "CONFLICTING"
        issue.isIssue = true
        for refused in [closed, draft, readOnly, conflicting, issue] {
            can.conversation = refused
            #expect(can.mergePrompt == nil && !can.autoMerge)
        }

        // The row is what the poll last said, so it wins over a page that loaded before.
        for section in PRSection.allCases {
            can.subject = .pullRequest(pr(section))
            #expect(can.mergePrompt?.title == (section == .draft ? nil : "PR"))
            // One that is ready merges at once instead.
            #expect(can.autoMerge == (section != .draft && section != .readyToMerge))
        }
        var conflictingRow = pr(.readyToMerge)
        conflictingRow.hasConflicts = true
        can.subject = .pullRequest(conflictingRow)
        can.conversation = open
        #expect(can.mergePrompt == nil)
    }

    @Test func theBarSuggestsNothingWhileClaudeWorksOrWithoutARow() {
        var can = ReviewAbilities(target: pr(.changesRequested).target, subject: .pullRequest(pr(.changesRequested)))
        // What the row says is enough until the conversation loads.
        #expect(can.suggestions == [.addressReviews])
        can.conversation = conversation(checks: "FAILURE", decision: "REVIEW_REQUIRED", mergeable: "CONFLICTING")
        #expect(can.suggestions == [.rebase, .addressReviews, .fixCI])
        can.isBusy = true
        #expect(can.suggestions.isEmpty)
        can.isBusy = false
        can.subject = nil
        #expect(can.suggestions.isEmpty && !can.work.suggestions.isEmpty)
    }

    // MARK: - On both devices

    enum Situation: CaseIterable { case notLoaded, ready, checksRunning, conflicting, draft, blockedBelow, claudeWorking }

    private func listed(_ situation: Situation) -> RemotePR {
        let section: PRSection = switch situation {
        case .draft: .draft
        case .checksRunning, .blockedBelow, .conflicting: .awaitingReview
        case .notLoaded, .ready, .claudeWorking: .readyToMerge
        }
        // Its own repo, since the conversation goes through the launch cache.
        var pr = pr(section, repo: "o/\(UUID().uuidString.lowercased())")
        pr.hasConflicts = situation == .conflicting
        return pr
    }

    private func loadConversation(_ situation: Situation, of pr: RemotePR) async throws {
        var loaded = conversation(checks: situation == .checksRunning ? "PENDING" : "SUCCESS", mergeable: pr.hasConflicts ? "CONFLICTING" : "MERGEABLE")
        (loaded.isDraft, loaded.can.review, loaded.can.merge) = (pr.isDraft, true, true)
        if situation == .blockedBelow {
            loaded.stack = PullRequestStack(number: 3, base: "main", entries: [(9, .approvalRequired), (1, nil)].map { number, blocker in
                .init(number: number, title: "", state: "OPEN", isDraft: false, url: "", headRef: "b\(number)", blocker: blocker)
            })
        }
        let subject = ConversationSubject.pullRequest(pr.ref)
        await ConversationCache.save(.init(conversation: loaded, fetchedAt: .now), for: subject)
        // Read back from the cache, so GitHub isn't asked; without it, it would be.
        try #require(await ConversationCache.load(subject) != nil)
        let model = actions.hub.model(for: pr.target).conversation
        await GitHubWork.$purpose.withValue(.prefetch) { await model.loadIfStale(subject, updatedAt: nil) }
    }

    @Test func thePhoneListsAnUnreviewedDraftAsItDoesATrial() {
        var conflicting = pr(.draft, number: 2)
        conflicting.hasConflicts = true
        store.remotePRs = [pr(.draft), conflicting, pr(.awaitingReview, number: 3)]
        let index = RemotePublisher(projects: projects, actions: actions, issues: IssueConversations()).index(documents: [:])
        func status(_ target: ReviewTarget) -> String? { index.item(key: target.storageKey)?.status }
        #expect(status(.trial(trial.id)) == "To review" && status(pr(.draft).target) == "To review")
        #expect(status(conflicting.target) == "Conflicts")
        #expect(status(pr(.awaitingReview, number: 3).target) == pr(.awaitingReview).statusTitle)
    }

    @Test(arguments: Situation.allCases)
    func thePhoneOffersWhatTheMacDoesButForTheDocumentedDifferences(situation: Situation) async throws {
        let pr = listed(situation)
        store.remotePRs = [pr]
        if situation == .claudeWorking {
            QuickActionRuns.save([QuickActionRun(
                jobId: "j", sessionId: nil, action: .custom, target: pr.target, title: "", url: nil, directory: "/r", startedAt: .now,
                phase: .working)], in: db)
        }
        if situation != .notLoaded { try await loadConversation(situation, of: pr) }
        let actions = ReviewActions.offline(actions.hub, QuickActionRunner(projects: projects, db: db))
        let mac = actions.abilities(for: actions.hub.model(for: pr.target))
        let index = RemotePublisher(projects: projects, actions: actions, issues: IssueConversations()).index(documents: [:])
        let phone = try #require(index.item(key: pr.target.storageKey)?.can)

        // The three differences: Approve waits for the conversation, Merge for the PRs below, and Deploy stays in the Mac's menu.
        #expect(mac.approve == (situation == .notLoaded ? .unknown : .yes) && phone.approve == (situation != .notLoaded))
        let merges = situation != .draft && situation != .conflicting
        #expect((mac.mergePrompt != nil) == merges && phone.merge == (merges && situation != .blockedBelow))
        #expect(mac.quickActions.contains(.deploy) == (situation != .draft && situation != .claudeWorking))
        #expect(phone.deploy == (situation == .ready) && mac.suggestions.contains(.deploy) == phone.deploy)
        // Everything else is the same.
        #expect(phone.autoMerge == (phone.merge && mac.autoMerge) && mac.autoMerge == [.checksRunning, .blockedBelow].contains(situation))
        #expect(phone.publish == mac.publish && mac.publish == (situation == .draft))
        #expect(!phone.discard && !mac.discardTrial)
        #expect(phone.sendToGitHub && mac.sendToGitHub)
        #expect(phone.quickActions.map(\.id) == RemotePublisher.phoneQuickActions.filter(mac.quickActions.contains).map(\.rawValue))
        #expect(phone.quickActions.isEmpty == (situation != .conflicting))
    }
}
