import Foundation

/// Something that left the sidebar: a thread marked done, a PR merged or closed, a trial gone unpublished.
public struct HistoryEntry: Codable, Identifiable, Hashable, Sendable {
    /// `InboxSubjectKind`'s API names for threads, plus `pullRequest` and `trial`.
    public enum Kind: String, Codable, Hashable, Sendable {
        case pullRequest, issue, release, discussion, commit, checkSuite, securityAlert, other, trial
    }

    public var id: String           // `item_key`
    public var kind: Kind
    public var title: String
    public var repo: String?        // "owner/name"
    public var number: Int?
    public var url: URL?
    public var threadId: String?    // the notification thread, when one was marked done
    public var branch: String?
    public var worktreePath: String?
    public var doneAt: Date

    public init(
        id: String, kind: Kind, title: String, repo: String? = nil, number: Int? = nil, url: URL? = nil, threadId: String? = nil,
        branch: String? = nil, worktreePath: String? = nil, doneAt: Date
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.repo = repo
        self.number = number
        self.url = url
        self.threadId = threadId
        self.branch = branch
        self.worktreePath = worktreePath
        self.doneAt = doneAt
    }

    public var pullRequest: PullRequestRef? {
        guard kind == .pullRequest, let repo, let number else { return nil }
        return PullRequestRef(repo: repo, number: number)
    }

    public static func threadKey(_ id: String) -> String { "thread:\(id)" }
    public static func trialKey(_ id: TrialID) -> String { "trial:\(id)" }
}

/// The `history` table, kept for `HistoryRecords.retention`.
public enum HistoryRecords {
    public static let retention: TimeInterval = 14 * 86400

    /// Newest first, from the last `retention`.
    public static func all(now: Date = .now, in db: Database = .shared) throws -> [HistoryEntry] {
        try db.query("SELECT * FROM history WHERE done_at >= ? ORDER BY done_at DESC, item_key", now.addingTimeInterval(-retention))
            .compactMap(entry)
    }

    /// Adds or refreshes each entry; a PR's thread and the PR leaving share one row, which keeps the thread id.
    public static func record(_ entries: [HistoryEntry], in db: Database = .shared) throws {
        guard !entries.isEmpty else { return }
        try db.transaction {
            for entry in entries {
                try db.execute(
                    """
                    INSERT INTO history (item_key, kind, title, repo, number, url, thread_id, branch, worktree_path, done_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (item_key) DO UPDATE SET
                        kind = excluded.kind, title = excluded.title, repo = excluded.repo, number = excluded.number,
                        url = coalesce(excluded.url, url), thread_id = coalesce(excluded.thread_id, thread_id),
                        branch = coalesce(excluded.branch, branch), worktree_path = coalesce(excluded.worktree_path, worktree_path),
                        done_at = excluded.done_at
                    """,
                    entry.id, entry.kind.rawValue, entry.title, entry.repo, entry.number, entry.url?.absoluteString, entry.threadId,
                    entry.branch, entry.worktreePath, entry.doneAt)
            }
            try db.execute("DELETE FROM history WHERE done_at < ?", entries.map(\.doneAt).max()!.addingTimeInterval(-retention))
        }
    }

    public static func delete(_ keys: [String], in db: Database = .shared) throws {
        try db.transaction {
            for key in keys { try db.execute("DELETE FROM history WHERE item_key = ?", key) }
        }
    }

    private static func entry(_ row: Row) -> HistoryEntry? {
        guard let id = row.string("item_key"), let kind = row.string("kind").flatMap(HistoryEntry.Kind.init(rawValue:)),
              let title = row.string("title"), let doneAt = row.date("done_at")
        else { return nil }
        return HistoryEntry(
            id: id, kind: kind, title: title, repo: row.string("repo"), number: row.int("number"),
            url: row.string("url").flatMap(URL.init(string:)), threadId: row.string("thread_id"), branch: row.string("branch"),
            worktreePath: row.string("worktree_path"), doneAt: doneAt)
    }
}
