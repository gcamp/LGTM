import Foundation

/// Claude's answer to one of a review's comments (`comment` is its short id, e.g. "c1"), or an overall reply when nil.
public struct ClaudeReply: Codable, Hashable, Sendable {
    public var id: Int64
    public var reviewKey: String
    public var comment: String?
    public var body: String
    public var commits: [String]
    public var at: Date?

    public init(id: Int64, reviewKey: String, comment: String?, body: String, commits: [String], at: Date?) {
        self.id = id
        self.reviewKey = reviewKey
        self.comment = comment
        self.body = body
        self.commits = commits
        self.at = at
    }
}

public enum ReplyError: Error, CustomStringConvertible, Equatable {
    case noReview(String)
    case unknownComment(String, known: [String])
    case emptyBody

    public var description: String {
        switch self {
        case .noReview(let key): "No review \(key); use the exact key from the review message."
        case .unknownComment(let id, let known):
            "The review has no comment \(id)" + (known.isEmpty ? "; reply with --overall." : " (it has \(known.joined(separator: ", "))).")
        case .emptyBody: "The reply is empty."
        }
    }
}

/// The `replies` table, which `lgtm reply` appends to and the app shows under each comment.
public enum ReplyRecords {
    /// In the order they were written.
    public static func all(in db: Database = .shared) throws -> [ClaudeReply] {
        try db.query("SELECT * FROM replies ORDER BY id").map(reply)
    }

    @discardableResult
    public static func add(
        to reviewKey: String, comment: String?, body: String, commits: [String] = [], at now: Date = .now, in db: Database = .shared
    ) throws -> ClaudeReply {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ReplyError.emptyBody }
        let commentId = comment.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")) }.flatMap { $0.isEmpty ? nil : $0 }
        let reply = try db.transaction {
            guard let review = try db.query("SELECT review_key, comments FROM reviews WHERE review_key = ?", reviewKey).first else {
                throw ReplyError.noReview(reviewKey)
            }
            if let commentId {
                let known = (review.json([CommentId].self, "comments") ?? []).compactMap(\.shortId)
                guard known.contains(commentId) else { throw ReplyError.unknownComment(commentId, known: known) }
            }
            let key = review.string("review_key") ?? reviewKey
            try db.execute(
                "INSERT INTO replies (review_key, comment_id, body, commits, created_at) VALUES (?, ?, ?, ?, ?)",
                key, commentId, text, try StateCoding.json(commits), now)
            let id = try db.query("SELECT last_insert_rowid() AS id").first?.int64("id") ?? 0
            return ClaudeReply(id: id, reviewKey: key, comment: commentId, body: text, commits: commits, at: now)
        }
        db.notifyChanged()
        return reply
    }

    private struct CommentId: Decodable {
        var shortId: String?
    }

    private static func reply(_ row: Row) -> ClaudeReply {
        ClaudeReply(
            id: row.int64("id") ?? 0, reviewKey: row.string("review_key") ?? "", comment: row.string("comment_id"),
            body: row.string("body") ?? "", commits: row.json([String].self, "commits") ?? [], at: row.date("created_at"))
    }
}
