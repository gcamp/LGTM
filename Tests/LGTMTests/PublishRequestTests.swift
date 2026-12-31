import Foundation
import Testing
@testable import LGTMApp
@testable import LGTMCore
@testable import lgtm

struct PublishRequestTests {
    let db: Database
    let notification = "me.gcamp.lgtm.test.\(UUID().uuidString)"
    let url = URL(string: "https://github.com/o/r/pull/7")!

    init() throws {
        db = try TestDatabase.make(changeNotification: notification)
        try addTrial("a")
    }

    private func addTrial(_ id: TrialID) throws {
        try TrialRecords.save(
            LocalTrial(
                id: id, repoPath: "/r", worktreePath: "/r", branch: id, baseRef: "origin/main", title: "T", body: "B", createdAt: TestDatabase.date),
            in: db)
    }

    private func run(_ args: String..., pickup: Duration = .seconds(10)) async -> ToolResult {
        await Tool(environment: [:], directory: "/", input: .text(""), database: db, pickupTimeout: pickup).run(["trial", "publish"] + args)
    }

    @MainActor @Test func theCLIWaitsForTheAppToPublish() async throws {
        var ran: [PublishRequest] = []
        let runner = PublishRequestRunner(db: db) { request in
            ran.append(request)
            try? TrialRecords.delete(request.trial, in: db)
            return .published(url: url, warning: "Look")
        }
        runner.start(name: notification)
        let result = await run("a", "--as-is")
        #expect(result.status == 0, "\(result.error ?? "")")
        let output = try #require(try JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: String])
        #expect(output["pullRequest"] == "o/r#7" && output["githubURL"] == url.absoluteString && output["warning"] == "Look")
        #expect(output["url"]?.hasSuffix("/pr/o/r/7") == true)
        // Asking again once the trial is gone gives its PR instead of publishing twice.
        #expect(await run("a") == result)
        #expect(ran.map(\.trial) == ["a"] && ran.first?.asIs == true)
    }

    @MainActor @Test func aFailureExitsNonZeroAndCanBeRetried() async throws {
        var outcomes: [PublishRequest.Outcome] = [.failed("No remote"), .published(url: url, warning: nil)]
        let runner = PublishRequestRunner(db: db) { _ in outcomes.removeFirst() }
        runner.start(name: notification)
        #expect(await run("a") == ToolResult(error: "No remote", status: 1))
        #expect(await run("a").status == 0)
    }

    @Test func withoutTheAppNothingIsLeftToPublishLater() async throws {
        let result = await run("a", pickup: .zero)
        #expect(result.status == 1 && result.error?.contains("isn't running") == true)
        #expect(try PublishRequests.take(in: db).isEmpty)
        #expect(await run("nope").error == TrialError.notFound("nope").description)
        #expect(await run().status == 2)
    }

    @Test func aRequestIsTakenOnceAndJoinedWhileItRuns() throws {
        let request = try PublishRequests.add(trial: "a", asIs: false, in: db)
        #expect(try PublishRequests.take(in: db).map(\.id) == [request.id])
        #expect(try PublishRequests.take(in: db).isEmpty)
        #expect(try PublishRequests.withdraw(request.id, in: db) == false)
        #expect(try PublishRequests.add(trial: "a", asIs: false, in: db).id == request.id)
    }

    @Test func staleRequestsExpireAndInterruptedOnesFail() throws {
        try PublishRequests.add(trial: "a", asIs: false, at: .now.addingTimeInterval(-60), in: db)
        #expect(try PublishRequests.take(in: db).isEmpty)
        let request = try PublishRequests.add(trial: "a", asIs: false, in: db)
        _ = try PublishRequests.take(in: db)
        try PublishRequests.recover(in: db)
        guard case .failed(let message) = try PublishRequests.record(request.id, in: db)?.outcome else {
            Issue.record("An interrupted publish should have failed")
            return
        }
        #expect(message.contains("LGTM quit"))
    }

    @MainActor @Test func unsentCommentsStopIt() async throws {
        let trial = LocalTrial(
            id: "unsent-\(UUID().uuidString)", repoPath: "/r", worktreePath: "/r", branch: "b", baseRef: "origin/main", title: "T", body: "B",
            createdAt: TestDatabase.date)
        try TrialStore.save(trial)
        defer { try? TrialStore.delete(trial.id) }
        try ReviewDraft(overallComment: "Wait").save(for: .trial(trial.id))
        let store = AppStore()
        let actions = ReviewActions.offline(ReviewHub(store: store), QuickActionRunner(projects: ProjectStore(store: store)))
        guard case .failed(let message) = await actions.publish(PublishRequest(id: UUID(), trial: trial.id, asIs: true)) else {
            Issue.record("It published over an unsent comment")
            return
        }
        #expect(message.contains("haven't sent"))
    }
}
