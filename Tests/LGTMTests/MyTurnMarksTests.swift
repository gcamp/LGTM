import Foundation
import Synchronization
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
        let result = MyTurnMarks.reconcile([waiting, pushed, ciFailing], records: records, verdicts: [:])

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
        marked.myTurnReason = .marked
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

    @Test func onlyAPersonsUnansweredCommentIsFeedback() {
        func remark(_ login: String, _ offset: TimeInterval, bot: Bool = false, bare: Bool = false) -> PRFeedback.Remark {
            .init(actor: GitHubActor(login: login, isBot: bot), at: marked + offset, isBareApproval: bare)
        }
        func feedback(_ remarks: [PRFeedback.Remark], lastCommit: TimeInterval = 0) -> PRFeedback? {
            PRFeedback.unanswered(in: remarks, author: "me", lastCommit: marked + lastCommit)
        }
        #expect(feedback([remark("me", 10), remark("alice", 20)]) == PRFeedback(login: "alice", at: marked + 20))
        #expect(feedback([remark("alice", 20), remark("bob", 30)])?.login == "bob")
        // Bots, a later reply, a later commit and a bare approval all leave nothing to answer.
        #expect(feedback([remark("ci", 20, bot: true)]) == nil)
        #expect(feedback([remark("alice", 20), remark("me", 30)]) == nil)
        #expect(feedback([remark("alice", 20)], lastCommit: 30) == nil)
        #expect(feedback([remark("alice", 20), remark("alice", 30, bare: true)]) == nil)
        // Someone else's approval doesn't answer it.
        #expect(feedback([remark("alice", 20), remark("bob", 30, bare: true)])?.login == "alice")
    }

    @Test func feedbackIsTheUsersTurnUntilDismissedOrRenewed() {
        var asked = pr(1, section: .awaitingReview, head: "aaa")
        asked.feedback = PRFeedback(login: "alice", at: marked)
        func reason(_ pr: RemotePR, dismissed: Date? = nil, records: [RemotePR.ID: MyTurnRecord] = [:]) -> MyTurnReason? {
            let verdicts = dismissed.map { [pr.id: MyTurnVerdict(feedbackAt: $0, needsUser: false)] } ?? [:]
            return MyTurnMarks.reconcile([pr], records: records, verdicts: verdicts).prs[0].myTurnReason
        }
        #expect(reason(asked) == .feedback)
        #expect(reason(asked, dismissed: marked) == nil)
        #expect(reason(asked, dismissed: marked - 1) == .feedback)
        // A mark of the user's own outlives the dismissal, and CI failing already says whose turn it is.
        #expect(reason(asked, dismissed: marked, records: [asked.id: MyTurnRecord(headOid: "aaa", markedAt: marked)]) == .marked)
        asked.section = .ciFailing
        #expect(reason(asked) == nil)
    }

    @MainActor @Test func claudeTakesBackATurnThatAsksNothing() async throws {
        let db = try TestDatabase.make()
        let store = AppStore(db: db)
        store.remotePRs = (1...3).map { number in
            var asked = pr(number, section: .awaitingReview, head: "aaa")
            asked.feedback = PRFeedback(login: "alice", at: marked)
            asked.myTurnReason = .feedback
            return asked
        }
        let asked = Mutex<[Int]>([])
        let judge = FeedbackJudge(store: store, db: db) { pr in
            asked.withLock { $0.append(pr.number) }
            if pr.number == 3 { throw ClaudePromptError(description: "Not logged in") }
            return pr.number == 1
        }
        await judge.judgeNewFeedback()
        await judge.judgeNewFeedback()
        // Asked once each; one it couldn't read stays the user's turn, with no verdict so the next launch asks again.
        #expect(asked.withLock { $0 } == [1, 2, 3])
        #expect(store.remotePRs.map(\.myTurn) == [true, false, true])
        #expect(MyTurnMarks.loadVerdicts(in: db) == [
            "o/r#1": MyTurnVerdict(feedbackAt: marked, needsUser: true), "o/r#2": MyTurnVerdict(feedbackAt: marked, needsUser: false),
        ])
        await FeedbackJudge(store: store, db: db) { pr in
            #expect(pr.number == 3)
            return true
        }.judgeNewFeedback()
        // Newer feedback is read again.
        store.remotePRs[0].feedback?.at = marked + 60
        await judge.judgeNewFeedback()
        #expect(asked.withLock { $0 } == [1, 2, 3, 1])
    }

    @MainActor @Test func aDismissalWhileClaudeReadsStands() async throws {
        let db = try TestDatabase.make()
        let store = AppStore(db: db)
        var asked = pr(1, section: .awaitingReview, head: "aaa")
        asked.feedback = PRFeedback(login: "alice", at: marked)
        asked.myTurnReason = .feedback
        store.remotePRs = [asked]
        let dismissal = MyTurnVerdict(feedbackAt: marked, needsUser: false)
        await FeedbackJudge(store: store, db: db) { pr in
            MyTurnMarks.save(dismissal, on: pr.id, in: db)
            return true
        }.judgeNewFeedback()
        #expect(MyTurnMarks.loadVerdicts(in: db) == ["o/r#1": dismissal])
    }

    @Test func thePromptHasWhatPeopleSaidOldestFirst() throws {
        var conversation = PRConversation(
            url: "u", updatedAt: marked, viewer: "me", state: "OPEN", isDraft: false, mergeable: "MERGEABLE")
        let alice = GitHubActor(login: "alice", isBot: false)
        let comment = ConversationComment(id: "c", author: alice, body: "Add a timeout", at: marked + 9)
        let thread = ConversationThread(id: "t", path: "a.swift", isResolved: false, isOutdated: false, hunk: [], comments: [comment])
        conversation.items = [
            TimelineItem(id: "3", kind: .review, at: marked + 10, actor: alice, verdict: "COMMENTED", threads: [thread]),
            TimelineItem(id: "2", kind: .comment, at: marked + 5, actor: GitHubActor(login: "ci", isBot: true), body: "Build passed"),
            TimelineItem(id: "1", kind: .comment, at: marked, actor: GitHubActor(login: "me", isBot: false), body: "Ready"),
        ]
        let prompt = FeedbackJudge.prompt(for: conversation)
        let ready = try #require(prompt.range(of: "me commented:\nReady")), ask = try #require(prompt.range(of: "alice on a.swift:\nAdd a timeout"))
        #expect(ready.lowerBound < ask.lowerBound && prompt.contains("alice reviewed (COMMENTED)") && !prompt.contains("Build passed"))
    }

    @Test func answeringInTheConversationEndsTheTurnButNotAMark() {
        var asked = pr(1, section: .awaitingReview, head: "aaa")
        asked.feedback = PRFeedback(login: "alice", at: marked)
        asked.myTurnReason = .feedback
        var conversation = PRConversation(
            url: "https://github.com/o/r/pull/1", updatedAt: marked, viewer: "me", state: "OPEN", isDraft: false, mergeable: "MERGEABLE")
        conversation.author = GitHubActor(login: "me", isBot: false)
        conversation.items = [TimelineItem(id: "1", kind: .comment, at: marked + 5, actor: GitHubActor(login: "bob", isBot: false))]
        var unanswered = asked
        unanswered.update(from: conversation)
        #expect(unanswered.myTurn)

        // A reply sits in the thread of the review it answers, which is older than the feedback.
        let reply = ConversationComment(id: "c", author: GitHubActor(login: "me", isBot: false), body: "Done", at: marked + 10)
        let thread = ConversationThread(id: "t", path: "a.swift", isResolved: false, isOutdated: false, hunk: [], comments: [reply])
        conversation.items.append(TimelineItem(
            id: "2", kind: .review, at: marked, actor: GitHubActor(login: "alice", isBot: false), threads: [thread]))
        var answered = asked
        answered.update(from: conversation)
        #expect(!answered.myTurn && answered.feedback == nil)
        asked.myTurnReason = .marked
        asked.update(from: conversation)
        #expect(asked.myTurn)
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
