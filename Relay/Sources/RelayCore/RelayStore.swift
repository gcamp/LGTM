import Foundation

/// A document's listing: what the Mac compares to skip unchanged uploads, and the phone to skip unchanged downloads.
public struct DocumentInfo: Codable, Equatable, Sendable {
    public var id: String
    public var hash: String
    public var size: Int
    public var updatedAt: Date
}

/// A stored document's sealed bytes and the hash the Mac gave it.
public struct StoredDocument: Equatable, Sendable {
    public var hash: String
    public var body: [UInt8]
    public var updatedAt: Date
}

/// A queued action or a result: an id the sender picked and sealed bytes the relay can't read.
public struct Envelope: Codable, Equatable, Sendable {
    public var id: String
    public var body: String     // base64 of the sealed bytes
    public var createdAt: Date

    public var bytes: [UInt8] { Data(base64Encoded: body).map(Array.init) ?? [] }
}

/// How long the relay keeps what nobody needs anymore.
public struct Retention: Sendable {
    /// Results, and the actions they answer.
    public var results: Duration = .seconds(14 * 86400)
    /// Documents the Mac stopped refreshing, and actions the Mac never picked up.
    public var stale: Duration = .seconds(30 * 86400)

    public init(results: Duration = .seconds(14 * 86400), stale: Duration = .seconds(30 * 86400)) {
        self.results = results
        self.stale = stale
    }
}

/// SQLite of opaque documents, queued actions and their results, by channel. Knows nothing of what they hold.
public actor RelayStore {
    private let db: SQLiteConnection
    private let now: @Sendable () -> Date
    /// What a long poll waits on.
    private enum Topic: Hashable {
        case document(channel: String, id: String)
        case actions(channel: String)
        case results(channel: String)
    }

    private var waiters: [Topic: [UUID: CheckedContinuation<Void, Never>]] = [:]

    public init(path: String, now: @escaping @Sendable () -> Date = Date.init) throws {
        db = try SQLiteConnection(path: path)
        self.now = now
        try db.script(Self.schema)
    }

    static let schema = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE IF NOT EXISTS documents (
            channel TEXT NOT NULL,
            id TEXT NOT NULL,
            hash TEXT NOT NULL,
            body BLOB NOT NULL,
            updated_at REAL NOT NULL,
            PRIMARY KEY (channel, id)
        );
        CREATE TABLE IF NOT EXISTS actions (
            seq INTEGER PRIMARY KEY AUTOINCREMENT,
            channel TEXT NOT NULL,
            id TEXT NOT NULL,
            body BLOB NOT NULL,
            created_at REAL NOT NULL,
            UNIQUE (channel, id)
        );
        CREATE TABLE IF NOT EXISTS results (
            channel TEXT NOT NULL,
            id TEXT NOT NULL,
            body BLOB NOT NULL,
            created_at REAL NOT NULL,
            PRIMARY KEY (channel, id)
        );
        """

    // MARK: - Documents

    public func documents(channel: String) throws -> [DocumentInfo] {
        try db.query(
            "SELECT id, hash, length(body) AS size, updated_at FROM documents WHERE channel = ? ORDER BY id", .text(channel)
        ).compactMap { row in
            guard let id = row["id"]?.text, let hash = row["hash"]?.text, let size = row["size"]?.integer,
                  let updated = row["updated_at"]?.real else { return nil }
            return DocumentInfo(id: id, hash: hash, size: Int(size), updatedAt: Date(timeIntervalSince1970: updated))
        }
    }

    public func document(channel: String, id: String) throws -> StoredDocument? {
        guard let row = try db.query(
            "SELECT hash, body, updated_at FROM documents WHERE channel = ? AND id = ?", .text(channel), .text(id)).first,
            let hash = row["hash"]?.text, let updated = row["updated_at"]?.real
        else { return nil }
        return StoredDocument(hash: hash, body: row["body"]?.blob ?? [], updatedAt: Date(timeIntervalSince1970: updated))
    }

    /// The document, waiting up to `timeout` for it to differ from `knownHash` while it doesn't.
    public func document(channel: String, id: String, unless knownHash: String?, waiting timeout: Duration) async throws -> StoredDocument? {
        try await read(.document(channel: channel, id: id), waiting: timeout) {
            try document(channel: channel, id: id)
        } until: { $0 == nil || $0?.hash != knownHash }
    }

    public func putDocument(channel: String, id: String, hash: String, body: [UInt8]) throws {
        try db.execute(
            "INSERT OR REPLACE INTO documents (channel, id, hash, body, updated_at) VALUES (?, ?, ?, ?, ?)",
            .text(channel), .text(id), .text(hash), .blob(body), .real(now().timeIntervalSince1970))
        wake(.document(channel: channel, id: id))
    }

    @discardableResult
    public func deleteDocument(channel: String, id: String) throws -> Bool {
        try db.execute("DELETE FROM documents WHERE channel = ? AND id = ?", .text(channel), .text(id)) > 0
    }

    // MARK: - Actions

    /// Queues an action once: sending the same id again changes nothing. Returns whether it was new.
    @discardableResult
    public func enqueue(channel: String, id: String, body: [UInt8]) throws -> Bool {
        let added = try db.execute(
            "INSERT OR IGNORE INTO actions (channel, id, body, created_at) VALUES (?, ?, ?, ?)",
            .text(channel), .text(id), .blob(body), .real(now().timeIntervalSince1970)) > 0
        if added { wake(.actions(channel: channel)) }
        return added
    }

    /// Actions with no result yet, oldest first.
    public func pending(channel: String) throws -> [Envelope] {
        try db.query(
            """
            SELECT a.id, a.body, a.created_at FROM actions a
            WHERE a.channel = ? AND NOT EXISTS (SELECT 1 FROM results r WHERE r.channel = a.channel AND r.id = a.id)
            ORDER BY a.seq
            """, .text(channel)
        ).compactMap(Self.envelope)
    }

    /// The pending actions, waiting up to `timeout` for one to arrive when there are none.
    public func pending(channel: String, waiting timeout: Duration) async throws -> [Envelope] {
        try await read(.actions(channel: channel), waiting: timeout) { try pending(channel: channel) } until: { !$0.isEmpty }
    }

    // MARK: - Long polls

    /// What `read` returns once it `isReady`, or whatever it returns at `timeout`.
    private func read<Value>(
        _ topic: Topic, waiting timeout: Duration, _ read: () throws -> Value, until isReady: (Value) -> Bool
    ) async throws -> Value {
        let deadline = ContinuousClock.now + timeout
        while true {
            let value = try read()
            let left = ContinuousClock.now.duration(to: deadline)
            guard !isReady(value), left > .zero else { return value }
            // No suspension between the read and registering, so a write in between can't be missed.
            await next(topic, within: left)
        }
    }

    private func next(_ topic: Topic, within timeout: Duration) async {
        await withCheckedContinuation { continuation in
            let id = UUID()
            waiters[topic, default: [:]][id] = continuation
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.expire(topic, id)
            }
        }
    }

    private func expire(_ topic: Topic, _ id: UUID) {
        waiters[topic]?.removeValue(forKey: id)?.resume()
    }

    private func wake(_ topic: Topic) {
        for continuation in waiters.removeValue(forKey: topic)?.values ?? [:].values {
            continuation.resume()
        }
    }

    // MARK: - Results

    /// Records the result of an action; the action leaves the pending list.
    public func putResult(channel: String, id: String, body: [UInt8]) throws {
        try db.execute(
            "INSERT OR REPLACE INTO results (channel, id, body, created_at) VALUES (?, ?, ?, ?)",
            .text(channel), .text(id), .blob(body), .real(now().timeIntervalSince1970))
        wake(.results(channel: channel))
    }

    /// The results there are for `ids`, waiting up to `timeout` for the first when there are none.
    public func results(channel: String, ids: [String], waiting timeout: Duration) async throws -> [Envelope] {
        try await read(.results(channel: channel), waiting: timeout) { try results(channel: channel, ids: ids) } until: { !$0.isEmpty }
    }

    public func results(channel: String, ids: [String]) throws -> [Envelope] {
        try ids.compactMap { id in
            try db.query("SELECT id, body, created_at FROM results WHERE channel = ? AND id = ?", .text(channel), .text(id))
                .first.flatMap(Self.envelope)
        }
    }

    private static func envelope(_ row: [String: SQLiteValue]) -> Envelope? {
        guard let id = row["id"]?.text, let created = row["created_at"]?.real else { return nil }
        return Envelope(id: id, body: Data(row["body"]?.blob ?? []).base64EncodedString(), createdAt: Date(timeIntervalSince1970: created))
    }

    // MARK: - Pruning

    /// Drops old results with their actions, actions never answered, and documents nobody refreshed.
    public func prune(_ retention: Retention) throws {
        let now = now().timeIntervalSince1970
        let results = now - Double(retention.results.components.seconds)
        let stale = now - Double(retention.stale.components.seconds)
        try db.execute(
            """
            DELETE FROM actions WHERE EXISTS (
                SELECT 1 FROM results r WHERE r.channel = actions.channel AND r.id = actions.id AND r.created_at < ?)
            """, .real(results))
        try db.execute("DELETE FROM results WHERE created_at < ?", .real(results))
        try db.execute("DELETE FROM actions WHERE created_at < ?", .real(stale))
        try db.execute("DELETE FROM documents WHERE updated_at < ?", .real(stale))
    }
}
