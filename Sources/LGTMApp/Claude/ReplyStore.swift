import Foundation
import Observation

/// Mirrors the `replies` table, which `lgtm reply` appends to, into `replies`; reloaded when the database reports a change.
@MainActor
@Observable
final class ReplyStore {
    /// Replies per review, keyed by `ReviewTarget.storageKey`.
    private(set) var replies: [String: [ClaudeReply]] = [:]
    /// Called with the replies that arrived since the last read; never for what was stored at start.
    @ObservationIgnored var onNewReplies: (@MainActor (String, [ClaudeReply]) -> Void)?

    @ObservationIgnored private let db: Database
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    /// The newest reply id read so far; nil until the first read.
    @ObservationIgnored private var lastSeenId: Int64?

    init(db: Database = .shared) {
        self.db = db
    }

    func replies(for target: ReviewTarget) -> [ClaudeReply] {
        replies[target.storageKey] ?? []
    }

    func start() {
        if lastSeenId == nil { reload() }
    }

    func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.reload()
        }
    }

    func reload() {
        guard let loaded = try? ReplyRecords.all(in: db) else { return }
        if let lastSeenId {
            let arrived = Dictionary(grouping: loaded.filter { $0.id > lastSeenId }, by: \.reviewKey)
            for (key, list) in arrived.sorted(by: { $0.key < $1.key }) { onNewReplies?(key, list) }
        }
        lastSeenId = max(lastSeenId ?? 0, loaded.last?.id ?? 0)
        let grouped = Dictionary(grouping: loaded, by: \.reviewKey)
        if grouped != replies { replies = grouped }
    }
}
