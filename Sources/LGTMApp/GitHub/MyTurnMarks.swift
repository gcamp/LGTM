import Foundation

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

/// "My turn" marks: PRs GitHub shows as awaiting review that actually wait on the user, the `my_turn_marks` table
/// keyed by `PullRequestRef.key`. The opposite of a handled mark.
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

    /// Sets `myTurn` on `prs`, drops records for closed PRs and those the user pushed to since.
    static func reconcile(_ prs: [RemotePR], records: [RemotePR.ID: MyTurnRecord]) -> Reconciliation {
        var result = Reconciliation()
        for var pr in prs {
            if let record = records[pr.id], !record.isTaken(byHead: pr.headOid) {
                result.records[pr.id] = record
                pr.myTurn = pr.section == .awaitingReview
            }
            result.prs.append(pr)
        }
        return result
    }

    /// Applies the stored marks to freshly fetched PRs and persists any pruning.
    static func apply(to prs: [RemotePR]) -> Reconciliation {
        let records = load()
        let result = reconcile(prs, records: records)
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
        remotePRs[index].myTurn = myTurn && remotePRs[index].section == .awaitingReview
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
