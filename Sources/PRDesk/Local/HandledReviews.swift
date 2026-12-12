import Foundation

/// The changes-requested review the user marked as dealt with, and the head commit at that time.
struct HandledRecord: Codable, Hashable {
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

/// Handled marks for "Changes requested" PRs, persisted in ~/.lgtm/handled.json keyed by "owner/name#n".
enum HandledReviews {
    struct Reconciliation {
        var prs: [RemotePR] = []
        var records: [RemotePR.ID: HandledRecord] = [:]
        var reopened: Set<RemotePR.ID> = []
    }

    static func load() -> [RemotePR.ID: HandledRecord] {
        StateCoding.load([RemotePR.ID: HandledRecord].self, from: PRDeskPaths.handledReviews) ?? [:]
    }

    static func save(_ records: [RemotePR.ID: HandledRecord]) {
        if records.isEmpty {
            try? FileManager.default.removeItem(at: PRDeskPaths.handledReviews)
        } else {
            try? StateCoding.save(records, to: PRDeskPaths.handledReviews)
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
