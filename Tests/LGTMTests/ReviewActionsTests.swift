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

    // MARK: - What a review allows

    private func conversation(checks: String?, decision: String? = "APPROVED", mergeable: String = "MERGEABLE") -> PRConversation {
        var conversation = PRConversation(
            url: "https://github.com/o/r/pull/1", updatedAt: TestDatabase.date, viewer: "me", state: "OPEN", isDraft: false,
            mergeable: mergeable, reviewDecision: decision)
        conversation.checksState = checks
        return conversation
    }

    private func pr(_ section: PRSection) -> RemotePR {
        RemotePR(
            repo: "o/r", number: 1, title: "PR", url: URL(string: "https://github.com/o/r/pull/1")!, headRef: "b",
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
}
