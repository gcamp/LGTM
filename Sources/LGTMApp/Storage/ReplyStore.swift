import Foundation
import Observation

/// Mirrors the `replies` table, which `lgtm reply` appends to, into `replies`; reloaded when the database reports a change.
@MainActor
@Observable
final class ReplyStore {
    /// Replies per review, keyed by `ReviewTarget.storageKey`.
    private(set) var replies: [String: [ClaudeReply]] = [:]
    private var readThrough: [String: Int64] = [:]

    /// Called with the replies that arrived since the last read; never for what was stored at start.
    @ObservationIgnored var onNewReplies: (@MainActor (String, [ClaudeReply]) -> Void)?

    @ObservationIgnored private let db: Database
    @ObservationIgnored private let reloads = Debouncer()
    /// The newest reply id read so far; nil until the first read.
    @ObservationIgnored private var lastSeenId: Int64?

    init(db: Database = .shared) {
        self.db = db
    }

    func replies(for target: ReviewTarget) -> [ClaudeReply] {
        replies[target.storageKey] ?? []
    }

    func unreadCount(for target: ReviewTarget) -> Int {
        let lastRead = readThrough[target.storageKey] ?? 0
        return replies(for: target).reversed().prefix { $0.id > lastRead }.count
    }

    /// Acknowledge only replies already loaded when the review opened.
    func markRead(_ target: ReviewTarget) throws {
        let key = target.storageKey
        guard let id = replies(for: target).last?.id, id > (readThrough[key] ?? 0) else { return }
        try db.execute("""
            INSERT INTO reply_reads (review_key, through_id) VALUES (?, ?)
            ON CONFLICT(review_key) DO UPDATE SET through_id = max(through_id, excluded.through_id)
            """, key, id)
        readThrough[key] = id
    }

    func start() {
        if lastSeenId == nil { reload() }
    }

    func scheduleReload() {
        reloads.schedule { [weak self] in self?.reload() }
    }

    func reload() {
        guard let loaded = try? ReplyRecords.all(in: db),
              let markers = try? db.query("SELECT review_key, through_id FROM reply_reads") else { return }
        var reads: [String: Int64] = [:]
        for row in markers {
            if let key = row.string("review_key") { reads[key] = row.int64("through_id") }
        }
        if reads != readThrough { readThrough = reads }
        if let lastSeenId {
            let arrived = Dictionary(grouping: loaded.filter { $0.id > lastSeenId }, by: \.reviewKey)
            for (key, list) in arrived.sorted(by: { $0.key < $1.key }) { onNewReplies?(key, list) }
        }
        lastSeenId = max(lastSeenId ?? 0, loaded.last?.id ?? 0)
        let grouped = Dictionary(grouping: loaded, by: \.reviewKey)
        if grouped != replies { replies = grouped }
    }
}
