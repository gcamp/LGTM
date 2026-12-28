import Foundation
import Testing
@testable import LGTMApp
import LGTMCore
import LGTMSync

/// Records what the executor asks of it; the head is what "GitHub" reports now.
@MainActor
final class RecordingPerformer: RemoteActionPerforming {
    var head: String?
    var link: URL?
    private(set) var performed: [UUID] = []
    private(set) var headLookups = 0

    init(head: String? = nil) {
        self.head = head
    }

    func currentHead(of target: RemoteTarget) async -> String? {
        headLookups += 1
        return head
    }

    func perform(_ action: RemoteAction) async -> RemoteActionResult {
        performed.append(action.id)
        return RemoteActionResult(id: action.id, outcome: .done, message: "ran", finishedAt: Date(timeIntervalSince1970: 1_800_000_000), link: link)
    }
}

@MainActor
struct RemoteActionExecutorTests {
    static let pr = RemoteTarget.pullRequest(repo: "owner/repo", number: 12)

    static func action(_ kind: RemoteAction.Kind, head: String? = "abc1234def") -> RemoteAction {
        RemoteAction(review: "owner_repo_12", target: pr, headSha: head, kind: kind)
    }

    @Test func aReplayedActionRunsOnceAndGetsItsFirstResultAgain() async throws {
        let performer = RecordingPerformer()
        let executor = RemoteActionExecutor(log: RemoteActionLog(db: try TestDatabase.make()), performer: performer)
        let action = Self.action(.approve(body: ""))
        let first = await executor.run(action)
        let second = await executor.run(action)
        #expect(performer.performed == [action.id])
        #expect(first.ranNow && !second.ranNow)
        #expect(second.result == first.result)
    }

    @Test func aSignInLinkIsAnsweredOnceAndNotKept() async throws {
        let performer = RecordingPerformer()
        performer.link = URL(string: "https://mac.ts.net/pair#token=abc")
        let executor = RemoteActionExecutor(log: RemoteActionLog(db: try TestDatabase.make()), performer: performer)
        let action = RemoteAction(review: "", target: nil, headSha: nil, kind: .signInToT3)
        #expect(action.isQuiet && !action.isReadMark)
        #expect(try SyncCoding.decoder.decode(RemoteAction.self, from: SyncCoding.encoder.encode(action)).kind == .signInToT3)
        let first = await executor.run(action).result
        #expect(first.link == performer.link)
        #expect(try SyncCoding.decoder.decode(RemoteActionResult.self, from: SyncCoding.encoder.encode(first)).link == first.link)
        #expect(await executor.run(action).result.link == nil)
    }

    @Test func theMemoryOutlivesTheExecutor() async throws {
        let db = try TestDatabase.make()
        let action = Self.action(.snooze(until: Date(timeIntervalSince1970: 1_800_000_000)))
        _ = await RemoteActionExecutor(log: RemoteActionLog(db: db), performer: RecordingPerformer()).run(action)
        let later = RecordingPerformer()
        let replay = await RemoteActionExecutor(log: RemoteActionLog(db: db), performer: later).run(action)
        #expect(later.performed.isEmpty)
        #expect(replay.result.outcome == .done)
    }

    @Test func anActionTheMacStoppedDuringIsNotRunAgain() async throws {
        let db = try TestDatabase.make()
        let action = Self.action(.merge(auto: false))
        #expect(try RemoteActionLog(db: db).claim(action.id) == .new)
        let performer = RecordingPerformer(head: "abc1234def")
        let (result, ranNow) = await RemoteActionExecutor(log: RemoteActionLog(db: db), performer: performer).run(action)
        #expect(!ranNow)
        #expect(result.outcome == .failed)
        #expect(performer.performed.isEmpty)
    }

    @Test func aMergeIsRefusedWhenTheBranchMoved() async throws {
        let performer = RecordingPerformer(head: "fff0000aaa")
        let executor = RemoteActionExecutor(log: RemoteActionLog(db: try TestDatabase.make()), performer: performer)
        let (result, _) = await executor.run(Self.action(.merge(auto: false)))
        #expect(result.outcome == .refused)
        #expect(result.message.contains("abc1234 → fff0000"))
        #expect(performer.performed.isEmpty)
    }

    @Test func aMergeRunsWhenTheHeadIsTheOneThePhoneSaw() async throws {
        let performer = RecordingPerformer(head: "ABC1234DEF")
        let executor = RemoteActionExecutor(log: RemoteActionLog(db: try TestDatabase.make()), performer: performer)
        let action = Self.action(.merge(auto: true))
        #expect(await executor.run(action).result.outcome == .done)
        #expect(performer.performed == [action.id])
    }

    @Test func aMergeNeedsTheHeadThePhoneSaw() async throws {
        let performer = RecordingPerformer(head: "abc1234def")
        let executor = RemoteActionExecutor(log: RemoteActionLog(db: try TestDatabase.make()), performer: performer)
        #expect(await executor.run(Self.action(.merge(auto: false), head: nil)).result.outcome == .refused)
        let unknown = RecordingPerformer(head: nil)
        let blind = RemoteActionExecutor(log: RemoteActionLog(db: try TestDatabase.make()), performer: unknown)
        #expect(await blind.run(Self.action(.merge(auto: false))).result.outcome == .refused)
        #expect(performer.performed.isEmpty && unknown.performed.isEmpty)
    }

    @Test func thePhoneNamesQuickActionsAsTheMacDoes() {
        for action in RemotePublisher.phoneQuickActions + [.deploy] {
            #expect(RemoteAction.quickActionTitles[action.rawValue] == action.title)
        }
    }

    @Test func deployNamesWhatBlocksIt() {
        #expect(AppActionPerformer.notDeployable(ReviewWork(approved: true)) == nil)
        #expect(AppActionPerformer.notDeployable(ReviewWork(ciFailing: true, approved: true)) == "CI is failing")
        #expect(AppActionPerformer.notDeployable(ReviewWork(approved: false))?.contains("approved") == true)
    }

    @Test func aDeployIsRefusedWhenTheBranchMovedLikeAMerge() async throws {
        let performer = RecordingPerformer(head: "fff0000aaa")
        let executor = RemoteActionExecutor(log: RemoteActionLog(db: try TestDatabase.make()), performer: performer)
        let (result, _) = await executor.run(Self.action(.quickAction("deploy")))
        #expect(result.outcome == .refused)
        #expect(result.message.hasSuffix("so it wasn't deployed."))
        #expect(performer.performed.isEmpty)
    }

    @Test func aTrialPublishesOnlyAtTheHeadThePhoneSaw() async throws {
        try await publishesOnlyAtTheHeadThePhoneSaw(.publish)
        try await publishesOnlyAtTheHeadThePhoneSaw(.publishAsIs)
    }

    private func publishesOnlyAtTheHeadThePhoneSaw(_ kind: RemoteAction.Kind) async throws {
        let trial = RemoteAction(review: "repo-branch", target: .trial("repo-branch"), headSha: "abc1234def", kind: kind)
        let moved = RecordingPerformer(head: "fff0000aaa")
        let refused = await RemoteActionExecutor(log: RemoteActionLog(db: try TestDatabase.make()), performer: moved).run(trial)
        #expect(refused.result.outcome == .refused)
        #expect(refused.result.message.hasSuffix("so it wasn't published."))
        #expect(moved.performed.isEmpty)
        let same = RecordingPerformer(head: "abc1234def")
        let ran = await RemoteActionExecutor(log: RemoteActionLog(db: try TestDatabase.make()), performer: same).run(trial)
        #expect(ran.result.outcome == .done)
        #expect(same.performed == [trial.id])
    }

    @Test func anOlderPhonesSmartPublishStillCleansUp() throws {
        let group = UUID()
        let request = RemoteAction.SmartPublish(group: group, members: [], publishing: [], instructions: "", asIs: true)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        json["asIs"] = nil
        let old = try JSONDecoder().decode(RemoteAction.SmartPublish.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.asIs == nil && old.group == group)
    }

    @Test func onlyAPublishOfTheSameThingOffersPublishAsIs() {
        let group = UUID()
        let smart = Self.action(.smartPublish(.init(group: group, members: [], publishing: [], instructions: "")))
        #expect(smart.publishes(group: group) && !smart.publishes(group: UUID()) && !smart.publishes())
        #expect(Self.action(.publish).publishes() && Self.action(.publishAsIs).publishes())
        #expect(!Self.action(.publish).publishes(group: group) && !Self.action(.markRead).publishes())
    }

    @Test func aTrialCanNeitherMergeNorDeploy() async throws {
        let performer = RecordingPerformer(head: "abc1234def")
        let executor = RemoteActionExecutor(log: RemoteActionLog(db: try TestDatabase.make()), performer: performer)
        let merge = RemoteAction(review: "repo-branch", target: .trial("repo-branch"), headSha: "abc1234def", kind: .merge(auto: false))
        #expect(await executor.run(merge).result.message == "Only a pull request can be merged.")
        #expect(performer.performed.isEmpty)
    }

    @Test func onlyMergesAndDeploysAskWhereTheBranchIs() async throws {
        let performer = RecordingPerformer(head: "moved")
        let executor = RemoteActionExecutor(log: RemoteActionLog(db: try TestDatabase.make()), performer: performer)
        #expect(await executor.run(Self.action(.approve(body: "LGTM"))).result.outcome == .done)
        #expect(await executor.run(Self.action(.reply(thread: RemoteAction.overallThread, text: "Thanks"))).result.outcome == .done)
        #expect(await executor.run(Self.action(.quickAction("fixCI"))).result.outcome == .done)
        #expect(performer.headLookups == 0)
    }

    // MARK: - Pinning to the head

    @Test func reviewsFromThePhoneArePinnedToTheHeadItSaw() {
        let approve = AppActionPerformer.pinned(.review(pullRequestId: "PR_1", event: .approve, body: ""), to: "abc")
        #expect(approve == .review(pullRequestId: "PR_1", event: .approve, body: "", commit: "abc"))
        #expect(approve.arguments.contains("commit=abc"))
        #expect(approve.arguments.contains { $0.contains("commitOID: $commit") })
        let reply = ConversationMutation.reply(threadId: "T", body: "ok")
        #expect(AppActionPerformer.pinned(reply, to: "abc") == reply)
        #expect(!ConversationMutation.review(pullRequestId: "PR_1", event: .approve, body: "").arguments
            .contains { $0.contains("commitOID") })
    }

    @Test func lineCommentsArePinnedSoAMovedBranchShowsThemOutdated() throws {
        let thread = try #require(DraftReviewThread(Self.comment("c1", "Why?", newLine: 3)))
        let review = ConversationMutation.submitReview(pullRequestId: "PR_1", event: .comment, body: "", threads: [thread], commit: "abc")
        let input = try #require(review.input)
        #expect(input.contains(#""commit":"abc""#))
        #expect(input.contains("commitOID: $commit"))
    }

    static func comment(_ id: String, _ text: String, newLine: Int? = nil) -> ReviewComment {
        ReviewComment(
            id: id, path: "a.swift", startKey: "n1", endKey: "n1", newStart: newLine, newEnd: newLine, lines: ["+x"], text: text)
    }

    @Test func thePhonesCommentsComeFirstAndTheMacsOwnStay() {
        let merged = AppActionPerformer.merged(
            phone: [Self.comment("p1", "phone"), Self.comment("m1", "edited")],
            mac: [Self.comment("m1", "mac"), Self.comment("m2", "mac only")])
        #expect(merged.map(\.id) == ["p1", "m1", "m2"])
        #expect(merged[1].text == "edited")
    }
}
