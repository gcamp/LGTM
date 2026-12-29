import Foundation

/// Why an awaiting-review PR waits on the user.
enum MyTurnReason: String, Codable, Sendable {
    case marked     // the user said so
    case feedback   // someone commented and the user hasn't answered
}

/// An awaiting-review PR the user marked as theirs to move, and its head commit then.
struct MyTurnRecord: Hashable {
    var headOid: String?
    var markedAt: Date

    /// Pushing is how the user takes their turn, so a new head commit ends it.
    func isTaken(byHead headOid: String?) -> Bool {
        guard let headOid, let marked = self.headOid else { return false }
        return headOid != marked
    }
}

/// Whether feedback needs the user: Claude's reading of it, or the user taking the PR out of My Turn.
struct MyTurnVerdict: Hashable {
    var feedbackAt: Date
    var needsUser: Bool

    func covers(_ feedback: PRFeedback) -> Bool { feedback.at <= feedbackAt }
    func dismisses(_ feedback: PRFeedback) -> Bool { !needsUser && covers(feedback) }
}

/// PRs GitHub shows as awaiting review that actually wait on the user: those they marked, in `my_turn_marks`, and those with
/// unanswered feedback, unless `my_turn_verdicts` says it asks nothing of them. Both tables are keyed by `PullRequestRef.key`.
enum MyTurnMarks {
    struct Reconciliation {
        var prs: [RemotePR] = []
        var records: [RemotePR.ID: MyTurnRecord] = [:]
    }

    static func load(in db: Database = .shared) -> [RemotePR.ID: MyTurnRecord] {
        var records: [RemotePR.ID: MyTurnRecord] = [:]
        for row in (try? db.query("SELECT * FROM my_turn_marks")) ?? [] {
            guard let id = row.string("pull_request"), let markedAt = row.date("marked_at") else { continue }
            records[id] = MyTurnRecord(headOid: row.string("head_oid"), markedAt: markedAt)
        }
        return records
    }

    static func save(_ records: [RemotePR.ID: MyTurnRecord], in db: Database = .shared) {
        do {
            try db.transaction {
                try db.execute("DELETE FROM my_turn_marks")
                for (id, record) in records {
                    try db.execute(
                        "INSERT INTO my_turn_marks (pull_request, head_oid, marked_at) VALUES (?, ?, ?)",
                        id, record.headOid, record.markedAt)
                }
            }
        } catch {
            NSLog("LGTM: couldn't save the my-turn marks: \(error)")
        }
    }

    static func loadVerdicts(in db: Database = .shared) -> [RemotePR.ID: MyTurnVerdict] {
        var verdicts: [RemotePR.ID: MyTurnVerdict] = [:]
        for row in (try? db.query("SELECT * FROM my_turn_verdicts")) ?? [] {
            guard let id = row.string("pull_request"), let feedbackAt = row.date("feedback_at"), let needsUser = row.int("needs_user")
            else { continue }
            verdicts[id] = MyTurnVerdict(feedbackAt: feedbackAt, needsUser: needsUser != 0)
        }
        return verdicts
    }

    static func save(_ verdict: MyTurnVerdict, on id: RemotePR.ID, in db: Database = .shared) {
        do {
            try db.execute(
                "INSERT OR REPLACE INTO my_turn_verdicts (pull_request, feedback_at, needs_user) VALUES (?, ?, ?)",
                id, verdict.feedbackAt, verdict.needsUser ? 1 : 0)
        } catch {
            NSLog("LGTM: couldn't save the my-turn verdict: \(error)")
        }
    }

    /// Sets `myTurnReason` on `prs`, drops records for closed PRs and those the user pushed to since.
    static func reconcile(_ prs: [RemotePR], records: [RemotePR.ID: MyTurnRecord], verdicts: [RemotePR.ID: MyTurnVerdict]) -> Reconciliation {
        var result = Reconciliation()
        for var pr in prs {
            var reason: MyTurnReason?
            if let feedback = pr.feedback, verdicts[pr.id]?.dismisses(feedback) != true { reason = .feedback }
            if let record = records[pr.id], !record.isTaken(byHead: pr.headOid) {
                result.records[pr.id] = record
                reason = .marked
            }
            pr.myTurnReason = pr.section == .awaitingReview ? reason : nil
            result.prs.append(pr)
        }
        return result
    }

    /// Applies the stored marks to freshly fetched PRs and persists any pruning.
    static func apply(to prs: [RemotePR]) -> Reconciliation {
        let records = load()
        let result = reconcile(prs, records: records, verdicts: loadVerdicts())
        if result.records != records { save(result.records) }
        return result
    }

    static func mark(_ pr: RemotePR) {
        var records = load()
        records[pr.id] = MyTurnRecord(headOid: pr.headOid, markedAt: .now)
        save(records)
    }

    static func unmark(_ pr: RemotePR) {
        var records = load()
        records[pr.id] = nil
        save(records)
        if let feedback = pr.feedback { save(MyTurnVerdict(feedbackAt: feedback.at, needsUser: false), on: pr.id) }
    }
}

extension AppStore {
    /// Persists the mark and updates the listed PR right away instead of waiting for the next poll.
    func setMyTurn(_ myTurn: Bool, for pr: RemotePR) {
        if myTurn {
            MyTurnMarks.mark(pr)
        } else {
            MyTurnMarks.unmark(pr)
        }
        guard let index = remotePRs.firstIndex(where: { $0.id == pr.id }) else { return }
        remotePRs[index].myTurnReason = myTurn && remotePRs[index].section == .awaitingReview ? .marked : nil
    }

    /// The listed PR behind a review, when it awaits review and so can be marked as the user's turn.
    func markablePR(_ target: ReviewTarget) -> RemotePR? {
        listedPR(target).flatMap { $0.section == .awaitingReview ? $0 : nil }
    }

    /// Marks them all as the user's turn, or unmarks them when every one already is.
    func toggleMyTurn(_ prs: [RemotePR]) {
        let myTurn = !prs.allSatisfy(\.myTurn)
        for pr in prs { setMyTurn(myTurn, for: pr) }
    }
}

/// The "Mark as My Turn" / "Unmark as My Turn" action for awaiting-review PRs, in title case for menus.
struct MyTurnAction {
    let prs: [RemotePR]

    var unmarks: Bool { prs.allSatisfy(\.myTurn) }
    var title: String { unmarks ? "Unmark as My Turn" : "Mark as My Turn" }
    var symbol: String { unmarks ? "arrow.uturn.backward.circle" : Glyph.myTurn.symbol }
}
