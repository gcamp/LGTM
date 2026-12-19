import Foundation

/// The phone actions the Mac has taken, in `remote_actions`. An id is recorded before its action runs, so a replay, a
/// retry or a crash midway never runs it a second time.
struct RemoteActionLog: Sendable {
    let db: Database

    enum Claim: Equatable {
        /// First sight: run it.
        case new
        /// Already taken; the result it got, or nil if the Mac stopped before it finished.
        case seen(RemoteActionResult?)
    }

    /// Records the id as taken if it wasn't, atomically, so two drains can't both run it.
    func claim(_ id: UUID, at now: Date = .now) throws -> Claim {
        try db.transaction {
            if let row = try db.query("SELECT result FROM remote_actions WHERE id = ?", id.uuidString).first {
                return .seen(row.json(RemoteActionResult.self, "result"))
            }
            try db.execute("INSERT INTO remote_actions (id, received_at) VALUES (?, ?)", id.uuidString, now)
            return .new
        }
    }

    func finish(_ result: RemoteActionResult) throws {
        try db.execute("UPDATE remote_actions SET result = ? WHERE id = ?", try StateCoding.json(result), result.id.uuidString)
    }

    /// Ids older than the relay keeps anything can't come back, so they can go.
    func prune(before date: Date) throws {
        try db.execute("DELETE FROM remote_actions WHERE received_at < ?", date)
    }
}
