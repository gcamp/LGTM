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

    @Test func aReviewAlreadyPublishingIsNotPublishedAgain() async throws {
        let target = ReviewTarget.trial(trial.id)
        let first = Task { await actions.publish([target], asIs: true) }
        for _ in 0..<100 where !actions.isPublishing(anyOf: [target]) { await Task.yield() }
        try #require(actions.isPublishing(anyOf: [target]))

        let fromPhone = await performer().perform(
            RemoteAction(review: target.storageKey, target: .trial(trial.id), headSha: nil, kind: .publishAsIs))
        #expect(fromPhone.outcome == .refused && fromPhone.message == "It's already publishing.")
        guard case .failed(let message) = await actions.publishAlone(target, asIs: true) else {
            Issue.record("It published twice")
            return
        }
        #expect(message.contains("already publishing"))

        #expect(await first.value.problems.count == 1)
        #expect(!actions.isPublishing(anyOf: [target]))
    }
}
