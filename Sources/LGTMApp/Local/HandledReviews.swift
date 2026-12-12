import Foundation

/// The changes-requested review the user marked as dealt with, and the head commit at that time.
struct HandledRecord: Hashable {
    var reviewSubmittedAt: Date?
    var headOid: String?
    var handledAt: Date

    /// Only a newer changes-requested review reopens it; new commits are how it usually gets handled.
    func isSuperseded(by changesRequestedAt: Date?) -> Bool {
        guard let changesRequestedAt else { return false }
        guard let reviewSubmittedAt else { return true }
        return changesRequestedAt > reviewSubmittedAt
    }
}

/// Handled marks for "Changes requested" PRs, the `handled_reviews` table keyed by "owner/name#n".
enum HandledReviews {
    struct Reconciliation {
        var prs: [RemotePR] = []
        var records: [RemotePR.ID: HandledRecord] = [:]
        var reopened: Set<RemotePR.ID> = []
    }

    static func load(in db: Database = .shared) -> [RemotePR.ID: HandledRecord] {
        var records: [RemotePR.ID: HandledRecord] = [:]
        for row in (try? db.query("SELECT * FROM handled_reviews")) ?? [] {
            guard let id = row.string("pull_request"), let handledAt = row.date("handled_at") else { continue }
            records[id] = HandledRecord(
                reviewSubmittedAt: row.date("review_submitted_at"), headOid: row.string("head_oid"), handledAt: handledAt)
        }
        return records
    }

    static func save(_ records: [RemotePR.ID: HandledRecord], in db: Database = .shared) {
        do {
            try db.transaction {
                try db.execute("DELETE FROM handled_reviews")
                for (id, record) in records {
                    try db.execute(
                        "INSERT INTO handled_reviews (pull_request, review_submitted_at, head_oid, handled_at) VALUES (?, ?, ?, ?)",
                        id, record.reviewSubmittedAt, record.headOid, record.handledAt)
                }
            }
        } catch {
            NSLog("LGTM: couldn't save the handled marks: \(error)")
        }
    }

    /// Sets `handled` on `prs`, drops records for closed PRs and those a newer review superseded.
    static func reconcile(_ prs: [RemotePR], records: [RemotePR.ID: HandledRecord]) -> Reconciliation {
        var result = Reconciliation()
        for var pr in prs {
            if let record = records[pr.id] {
                if record.isSuperseded(by: pr.changesRequestedAt) {
                    result.reopened.insert(pr.id)
                } else {
                    result.records[pr.id] = record
                    pr.handled = pr.section == .changesRequested
                }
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
        records[pr.id] = HandledRecord(reviewSubmittedAt: pr.changesRequestedAt, headOid: pr.headOid, handledAt: .now)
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
    func setHandled(_ handled: Bool, for pr: RemotePR) {
        if handled {
            HandledReviews.mark(pr)
        } else {
            HandledReviews.unmark(pr)
        }
        guard let index = remotePRs.firstIndex(where: { $0.id == pr.id }) else { return }
        remotePRs[index].handled = handled && remotePRs[index].section == .changesRequested
    }

    /// The listed PR behind a review, when it has changes requested and so can be marked handled.
    func handleablePR(_ target: ReviewTarget) -> RemotePR? {
        guard case .pullRequest(let repo, let number) = target else { return nil }
        return remotePRs.first { $0.repo == repo && $0.number == number && $0.section == .changesRequested }
    }

    /// Marks them all handled, or unmarks them when every one already is.
    func toggleHandled(_ prs: [RemotePR]) {
        let handled = !prs.allSatisfy(\.handled)
        for pr in prs { setHandled(handled, for: pr) }
    }
}

/// The "Mark as Handled" / "Unmark as Handled" action for changes-requested PRs, in title case for menus.
struct HandledAction {
    let prs: [RemotePR]

    var unmarks: Bool { prs.allSatisfy(\.handled) }
    var title: String { unmarks ? "Unmark as Handled" : "Mark as Handled" }
    var symbol: String { unmarks ? "arrow.uturn.backward.circle" : "checkmark.circle" }
}
