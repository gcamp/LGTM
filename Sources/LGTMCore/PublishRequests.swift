import Foundation

/// A publish asked for with `lgtm trial publish`. The app runs it, since only it can clean up, stack and hand over a trial.
public struct PublishRequest: Hashable, Sendable {
    public enum Outcome: Codable, Hashable, Sendable {
        /// `warning` is what still needs a look, though the PR is out.
        case published(url: URL, warning: String?)
        case failed(String)
    }

    public var id: UUID
    public var trial: TrialID
    /// Skips Claude's cleanup of what the PR says.
    public var asIs: Bool
    /// When the app took it, nil while it waits.
    public var startedAt: Date?
    public var outcome: Outcome?
}

/// The `publish_requests` table: the CLI adds a request and waits on it, the app takes it and records what came of it.
public enum PublishRequests {
    /// A request the app didn't take by then is dropped, so opening LGTM later never publishes by surprise.
    static let lifetime: TimeInterval = 30

    /// Joins the trial's publish when one is under way, and returns the finished one when the trial is already a PR.
    @discardableResult
    public static func add(trial: TrialID, asIs: Bool, at now: Date = .now, in db: Database = .shared) throws -> PublishRequest {
        let request = try db.transaction {
            try dropExpired(at: now, in: db)
            let latest = try db.query(
                "SELECT * FROM publish_requests WHERE trial = ? ORDER BY requested_at DESC LIMIT 1", trial).first.flatMap(parse)
            if let latest, latest.outcome == nil { return latest }
            guard try TrialRecords.record(trial, in: db) != nil else {
                if let latest, case .published = latest.outcome { return latest }
                throw TrialError.notFound(trial)
            }
            let request = PublishRequest(id: UUID(), trial: trial, asIs: asIs)
            try db.execute(
                "INSERT INTO publish_requests (id, trial, as_is, requested_at) VALUES (?, ?, ?, ?)",
                request.id.uuidString, trial, asIs, now)
            return request
        }
        db.notifyChanged()
        return request
    }

    public static func record(_ id: UUID, in db: Database = .shared) throws -> PublishRequest? {
        try db.query("SELECT * FROM publish_requests WHERE id = ?", id.uuidString).first.flatMap(parse)
    }

    /// Takes back a request the app hasn't started; false when it has.
    public static func withdraw(_ id: UUID, in db: Database = .shared) throws -> Bool {
        try db.transaction {
            try db.execute("DELETE FROM publish_requests WHERE id = ? AND started_at IS NULL", id.uuidString)
            return try record(id, in: db) == nil
        }
    }

    /// The waiting requests, oldest first, marked as started so nothing else runs them.
    public static func take(at now: Date = .now, in db: Database = .shared) throws -> [PublishRequest] {
        try db.transaction {
            try dropExpired(at: now, in: db)
            let waiting = try db.query("SELECT * FROM publish_requests WHERE started_at IS NULL ORDER BY requested_at").compactMap(parse)
            for request in waiting {
                try db.execute("UPDATE publish_requests SET started_at = ? WHERE id = ?", now, request.id.uuidString)
            }
            return waiting
        }
    }

    public static func finish(_ id: UUID, _ outcome: PublishRequest.Outcome, in db: Database = .shared) throws {
        try db.execute("UPDATE publish_requests SET outcome = ? WHERE id = ?", try StateCoding.json(outcome), id.uuidString)
    }

    /// At launch: fails what the app was running when it quit, and forgets requests older than 30 days.
    public static func recover(at now: Date = .now, in db: Database = .shared) throws {
        let interrupted = PublishRequest.Outcome.failed("LGTM quit while publishing it. Check GitHub for its PR before trying again.")
        try db.execute(
            "UPDATE publish_requests SET outcome = ? WHERE started_at IS NOT NULL AND outcome IS NULL", try StateCoding.json(interrupted))
        try db.execute("DELETE FROM publish_requests WHERE requested_at < ?", now.addingTimeInterval(-30 * 86_400))
    }

    private static func dropExpired(at now: Date, in db: Database) throws {
        try db.execute("DELETE FROM publish_requests WHERE started_at IS NULL AND requested_at < ?", now.addingTimeInterval(-lifetime))
    }

    private static func parse(_ row: Row) -> PublishRequest? {
        guard let id = row.string("id").flatMap(UUID.init(uuidString:)), let trial = row.string("trial") else { return nil }
        return PublishRequest(
            id: id, trial: trial, asIs: row.bool("as_is") ?? false, startedAt: row.date("started_at"),
            outcome: row.json(PublishRequest.Outcome.self, "outcome"))
    }
}
