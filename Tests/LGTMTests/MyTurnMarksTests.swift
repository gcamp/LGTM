import Foundation
import Testing
@testable import LGTMApp

struct MyTurnMarksTests {
    private let marked = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func reconcileKeepsTheMarkUntilAPush() {
        let record = MyTurnRecord(headOid: "aaa", markedAt: marked)
        let waiting = pr(1, section: .awaitingReview, head: "aaa")
        let pushed = pr(2, section: .awaitingReview, head: "bbb")
        let ciFailing = pr(3, section: .ciFailing, head: "aaa")
        let records = [waiting.id: record, pushed.id: record, ciFailing.id: record, "o/r#99": record]
        let result = MyTurnMarks.reconcile([waiting, pushed, ciFailing], records: records)

        #expect(result.prs.map(\.myTurn) == [true, false, false])
        #expect(result.prs.map(\.needsAttention) == [true, false, true])
        // A new head ends the turn; a detour through CI failing keeps the record; a closed PR drops it.
        #expect(Set(result.records.keys) == [waiting.id, ciFailing.id])
    }

    @Test func aRecordWithoutAHeadSurvivesAnyHead() {
        #expect(!MyTurnRecord(headOid: nil, markedAt: marked).isTaken(byHead: "aaa"))
        #expect(!MyTurnRecord(headOid: "aaa", markedAt: marked).isTaken(byHead: nil))
        #expect(MyTurnRecord(headOid: "aaa", markedAt: marked).isTaken(byHead: "bbb"))
    }

    @Test func savesAndLoadsMarks() throws {
        let db = try TestDatabase.make()
        let records = ["o/r#1": MyTurnRecord(headOid: "aaa", markedAt: marked), "o/r#2": MyTurnRecord(headOid: nil, markedAt: marked)]
        MyTurnMarks.save(records, in: db)
        #expect(MyTurnMarks.load(in: db) == records)
        MyTurnMarks.save([:], in: db)
        #expect(MyTurnMarks.load(in: db).isEmpty)
    }

    @Test func aMarkedPRNeedsTheUser() {
        var marked = pr(1, section: .awaitingReview, head: "aaa")
        marked.myTurn = true
        let statuses = SidebarStatus.of(.pullRequest(marked), review: .unreviewed, quickActionRunning: false)
        #expect(statuses == [.myTurn])
        #expect(!SidebarTail.isWaiting(statuses) && !statuses.isDisjoint(with: SidebarStatus.needsMe))
        #expect(Glyph(item: .pullRequest(marked)).symbol == Glyph.myTurn.symbol)
        #expect(MyTurnAction(prs: [marked]).title == "Unmark as My Turn")
        #expect(MyTurnAction(prs: [marked, pr(2, section: .awaitingReview, head: "b")]).title == "Mark as My Turn")
    }

    @Test func aPRWithNoReviewerNeedsTheUser() {
        var lonely = pr(1, section: .awaitingReview, head: "aaa")
        lonely.hasNoReviewers = true
        let statuses = SidebarStatus.of(.pullRequest(lonely), review: .unreviewed, quickActionRunning: false)
        #expect(statuses == [.awaitingReview, .myTurn])
        #expect(!SidebarTail.isWaiting(statuses) && !statuses.isDisjoint(with: SidebarStatus.needsMe))
    }

    @MainActor @Test func onlyAwaitingReviewPRsCanBeMarked() throws {
        let store = AppStore(db: try TestDatabase.make())
        store.remotePRs = [pr(1, section: .awaitingReview, head: "a"), pr(2, section: .changesRequested, head: "b")]
        #expect(store.markablePR(.pullRequest(PullRequestRef(repo: "o/r", number: 1)))?.number == 1)
        #expect(store.markablePR(.pullRequest(PullRequestRef(repo: "o/r", number: 2))) == nil)
        #expect(store.markablePR(.trial("t")) == nil)
    }

    private func pr(_ number: Int, section: PRSection, head: String) -> RemotePR {
        RemotePR(
            repo: "o/r", number: number, title: "PR \(number)", url: URL(string: "https://github.com/o/r/pull/\(number)")!,
            headRef: "b\(number)", isDraft: false, section: section, updatedAt: marked, headOid: head)
    }
}
