import Foundation
import Synchronization

/// What the app loads from GitHub, for telling which waits prefetching could remove and what it costs in requests.
public enum GitHubSurface: String, Codable, Sendable, CaseIterable {
    case diff, conversation, reviewers, labels, assignees, merge, quickAction
    /// Background lists: the open-PR search and the notifications inbox.
    case pullRequests, inbox
    case other
}

/// Why a load runs; carried to `Shell.run` as a task local, so each `gh` call is counted against it.
public enum GitHubWork {
    public enum Purpose: String, Codable, Sendable, CaseIterable {
        /// The user opened what it loads, or did something there.
        case view
        /// Loaded ahead in case the user opens it.
        case prefetch
        /// A timer keeping a list current.
        case poll
    }

    @TaskLocal public static var surface: GitHubSurface = .other
    @TaskLocal public static var purpose: Purpose = .view
}

/// How a view that needed GitHub data got it: already loaded, after a wait, or never.
public enum WaitOutcome: String, Codable, Sendable, CaseIterable {
    case ready, loaded, failed
    /// The user moved on before it arrived.
    case left
}

/// One time a view needed GitHub data. `source` is who loaded the data a ready view showed, or who was already
/// loading it when a wait began (nil when nothing was).
public struct WaitRecord: Equatable, Sendable {
    public var surface: GitHubSurface
    public var subject: String
    public var startedAt: Date
    public var seconds: Double
    public var outcome: WaitOutcome
    public var source: GitHubWork.Purpose?

    public init(
        surface: GitHubSurface, subject: String, startedAt: Date, seconds: Double, outcome: WaitOutcome,
        source: GitHubWork.Purpose?
    ) {
        self.surface = surface
        self.subject = subject
        self.startedAt = startedAt
        self.seconds = seconds
        self.outcome = outcome
        self.source = source
    }
}

/// The `ui_waits` and `github_requests` tables. Only the app records; the CLI reads them for `lgtm waits`.
public enum Telemetry {
    public static let retention: TimeInterval = 30 * 86_400

    private static let requestLog = Mutex<Database?>(nil)

    /// Starts counting the `gh` API calls this process makes into `db`.
    public static func countRequests(in db: Database) {
        requestLog.withLock { $0 = db }
    }

    /// Counts one `gh` API call against the running task's surface and purpose.
    static func noteRequest(at now: Date = .now) {
        guard let db = requestLog.withLock({ $0 }) else { return }
        try? countRequest(surface: GitHubWork.surface, purpose: GitHubWork.purpose, at: now, in: db)
    }

    static func countRequest(surface: GitHubSurface, purpose: GitHubWork.Purpose, at now: Date, in db: Database) throws {
        let hour = (now.timeIntervalSince1970 / 3600).rounded(.down) * 3600
        try db.execute(
            """
            INSERT INTO github_requests (hour, surface, purpose, count) VALUES (?, ?, ?, 1)
            ON CONFLICT (hour, surface, purpose) DO UPDATE SET count = count + 1
            """, hour, surface.rawValue, purpose.rawValue)
    }

    public static func record(_ wait: WaitRecord, in db: Database = .shared) throws {
        try db.execute(
            "INSERT INTO ui_waits (surface, subject, started_at, seconds, outcome, source) VALUES (?, ?, ?, ?, ?, ?)",
            wait.surface.rawValue, wait.subject, wait.startedAt, wait.seconds, wait.outcome.rawValue, wait.source?.rawValue)
    }

    public static func waits(since: Date, in db: Database = .shared) throws -> [WaitRecord] {
        try db.query("SELECT * FROM ui_waits WHERE started_at >= ? ORDER BY started_at", since).compactMap { row in
            guard let surface = row.string("surface").flatMap(GitHubSurface.init), let subject = row.string("subject"),
                  let startedAt = row.date("started_at"), let seconds = row.double("seconds"),
                  let outcome = row.string("outcome").flatMap(WaitOutcome.init)
            else { return nil }
            return WaitRecord(
                surface: surface, subject: subject, startedAt: startedAt, seconds: seconds, outcome: outcome,
                source: row.string("source").flatMap(GitHubWork.Purpose.init))
        }
    }

    /// `gh` API calls since `since`, by surface and purpose.
    public static func requests(since: Date, in db: Database = .shared) throws -> [GitHubSurface: [GitHubWork.Purpose: Int]] {
        let hour = (since.timeIntervalSince1970 / 3600).rounded(.down) * 3600
        var counts: [GitHubSurface: [GitHubWork.Purpose: Int]] = [:]
        let rows = try db.query(
            "SELECT surface, purpose, SUM(count) AS count FROM github_requests WHERE hour >= ? GROUP BY surface, purpose", hour)
        for row in rows {
            guard let surface = row.string("surface").flatMap(GitHubSurface.init),
                  let purpose = row.string("purpose").flatMap(GitHubWork.Purpose.init), let count = row.int("count")
            else { continue }
            counts[surface, default: [:]][purpose] = count
        }
        return counts
    }

    public static func prune(before cutoff: Date = .now.addingTimeInterval(-retention), in db: Database = .shared) throws {
        try db.execute("DELETE FROM ui_waits WHERE started_at < ?", cutoff)
        try db.execute("DELETE FROM github_requests WHERE hour < ?", cutoff)
    }
}

/// Per surface: how often a view found its data ready, how long the rest waited, and the requests spent on it.
public struct WaitSummary: Encodable, Equatable, Sendable {
    public struct Surface: Encodable, Equatable, Sendable {
        public var surface: GitHubSurface
        /// Times a view needed the data.
        public var needed = 0
        public var ready = 0
        /// Ready thanks to a prefetch.
        public var readyFromPrefetch = 0
        public var waited = 0
        /// Waits that began while a prefetch or poll was already loading it: prefetched, but too late.
        public var waitedOnPrefetch = 0
        public var failed = 0
        public var left = 0
        public var readyPercent = 0.0
        public var waitSeconds = Seconds()
        /// `gh` API calls by purpose.
        public var requests: [String: Int] = [:]
    }

    public struct Seconds: Encodable, Equatable, Sendable {
        public var total = 0.0
        public var p50 = 0.0
        public var p90 = 0.0
        public var max = 0.0

        init() {}

        init(_ values: [Double]) {
            let sorted = values.sorted()
            guard let last = sorted.last else { return }
            total = Self.round(sorted.reduce(0, +))
            p50 = Self.round(Self.percentile(sorted, 0.5))
            p90 = Self.round(Self.percentile(sorted, 0.9))
            max = Self.round(last)
        }

        private static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
            sorted[min(sorted.count - 1, Int((Double(sorted.count) * fraction).rounded(.up)) - 1)]
        }

        private static func round(_ value: Double) -> Double { (value * 100).rounded() / 100 }
    }

    public struct Wait: Encodable, Equatable, Sendable {
        public var surface: GitHubSurface
        public var subject: String
        /// Local time, so it reads in the user's time zone.
        public var at: String
        public var seconds: Double
        public var outcome: WaitOutcome
        public var source: GitHubWork.Purpose?
    }

    public var since: String
    public var surfaces: [Surface]
    /// The longest waits, longest first.
    public var slowest: [Wait]

    public init(
        waits: [WaitRecord], requests: [GitHubSurface: [GitHubWork.Purpose: Int]], since: Date, slowestCount: Int = 10,
        timeZone: TimeZone = .current
    ) {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        self.since = formatter.string(from: since)
        let bySurface = Dictionary(grouping: waits, by: \.surface)
        surfaces = GitHubSurface.allCases.compactMap { surface in
            let waits = bySurface[surface] ?? []
            let spent = requests[surface] ?? [:]
            guard !waits.isEmpty || !spent.isEmpty else { return nil }
            var entry = Surface(surface: surface)
            entry.needed = waits.count
            entry.ready = waits.count { $0.outcome == .ready }
            entry.readyFromPrefetch = waits.count { $0.outcome == .ready && $0.source == .prefetch }
            let blocked = waits.filter { $0.outcome != .ready }
            entry.waited = waits.count { $0.outcome == .loaded }
            entry.waitedOnPrefetch = blocked.count { $0.source != nil }
            entry.failed = waits.count { $0.outcome == .failed }
            entry.left = waits.count { $0.outcome == .left }
            entry.readyPercent = waits.isEmpty ? 0 : (Double(entry.ready) * 1000 / Double(waits.count)).rounded() / 10
            entry.waitSeconds = Seconds(blocked.map(\.seconds))
            entry.requests = Dictionary(uniqueKeysWithValues: spent.map { ($0.key.rawValue, $0.value) })
            return entry
        }
        slowest = waits.filter { $0.outcome != .ready }.sorted { $0.seconds > $1.seconds }.prefix(slowestCount).map {
            Wait(
                surface: $0.surface, subject: $0.subject, at: formatter.string(from: $0.startedAt),
                seconds: (($0.seconds * 100).rounded() / 100), outcome: $0.outcome, source: $0.source)
        }
    }
}
