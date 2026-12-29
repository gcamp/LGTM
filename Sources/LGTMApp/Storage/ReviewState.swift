import Foundation

/// A line comment anchored to diff rows; row keys are "n<new line>" or "o<old line>" for removed lines.
/// Once sent it becomes a thread: Claude's replies and the user's follow-ups hang off its `shortId`.
struct ReviewComment: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var path: String
    var startKey: String
    var endKey: String
    var newStart: Int?
    var newEnd: Int?
    var oldStart: Int?
    var oldEnd: Int?
    var lines: [String]         // quoted diff lines, each with its +/-/space prefix
    var text: String
    var shortId: String?        // "c1", stable for the life of the review; Claude replies to it
    var sentAt: Date?           // nil while the comment waits for the next Send
    var resolved: Bool?

    var isSent: Bool { sentAt != nil }
    var isResolved: Bool { resolved == true }
    var label: String { shortId.map { "[\($0)]" } ?? "" }

    /// "path:12", "path:12-15", or the old-side range when only removed lines are selected.
    var location: String {
        if let newStart {
            let end = newEnd ?? newStart
            return end == newStart ? "\(path):\(newStart)" : "\(path):\(newStart)-\(end)"
        }
        if let oldStart {
            let end = oldEnd ?? oldStart
            let range = end == oldStart ? "\(oldStart)" : "\(oldStart)-\(end)"
            return "\(path):\(range) (removed lines, old numbering)"
        }
        return path
    }
}

/// The user's reply on a thread (`commentId` is a comment's `shortId`), or an overall note when it is nil.
struct FollowUp: Codable, Hashable, Identifiable, Sendable {
    var id: String
    var commentId: String?
    var text: String
    var createdAt: Date
    var sentAt: Date?
}

/// A `claude --bg` session or T3 thread LGTM started or resumed for a review.
struct BackgroundRun: AgentOwned, Codable, Hashable, Sendable {
    var jobId: String           // the short id `claude attach/logs/stop` take, or the T3 thread id
    var sessionId: String?
    var directory: String
    var resumed: Bool
    var app: AgentApp? = nil    // nil for runs recorded before T3, all Claude

    /// The T3 thread the run is, if it is one.
    var threadId: String? { owner == .t3 ? jobId : nil }
}

/// How the last review reached Claude, kept so the banner survives switching reviews and relaunching.
struct DeliveryRecord: Codable, Hashable, Sendable {
    enum Route: String, Codable, Sendable { case live, background, clipboard }

    var route: Route
    var at: Date
    var sessionName: String?
    var sessionId: String?
    var run: BackgroundRun?
    var failure: String?
    var replyCountAtSend: Int
    var dismissed: Bool?
    var failedReplyThreadID: String?
    var failedReplyIDs: Set<String>?
}

/// The review for a target, a row of `reviews`: pending and sent comments (threads), follow-ups and delivery.
struct ReviewDraft: Codable, Hashable, Sendable {
    var comments: [ReviewComment] = []
    var overallComment: String = ""
    var followUps: [FollowUp] = []
    var nextCommentNumber: Int = 1
    var delivery: DeliveryRecord?
    var lastSentMessage: String?
    var lastSentAt: Date?

    var pendingComments: [ReviewComment] { comments.filter { !$0.isSent } }
    var pendingFollowUps: [FollowUp] { followUps.filter { $0.sentAt == nil } }
    var pendingCount: Int { pendingComments.count + pendingFollowUps.count }

    var hasPendingOverall: Bool { !overallComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    static func load(for target: ReviewTarget, in db: Database = .shared) -> ReviewDraft {
        guard let row = (try? db.query("SELECT * FROM reviews WHERE review_key = ?", target.storageKey))?.first else {
            return ReviewDraft()
        }
        return ReviewDraft(
            comments: row.json([ReviewComment].self, "comments") ?? [], overallComment: row.string("overall_comment") ?? "",
            followUps: row.json([FollowUp].self, "follow_ups") ?? [], nextCommentNumber: row.int("next_comment_number") ?? 1,
            delivery: row.json(DeliveryRecord.self, "delivery"), lastSentMessage: row.string("last_sent_message"),
            lastSentAt: row.date("last_sent_at"))
    }

    /// An upsert, not a replace: replacing the row would delete Claude's replies with it.
    func save(for target: ReviewTarget, in db: Database = .shared) throws {
        try db.execute(
            """
            INSERT INTO reviews (review_key, comments, overall_comment, follow_ups, next_comment_number, delivery,
                last_sent_message, last_sent_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (review_key) DO UPDATE SET comments = excluded.comments, overall_comment = excluded.overall_comment,
                follow_ups = excluded.follow_ups, next_comment_number = excluded.next_comment_number,
                delivery = excluded.delivery, last_sent_message = excluded.last_sent_message, last_sent_at = excluded.last_sent_at
            """,
            target.storageKey, try StateCoding.json(comments), overallComment, try StateCoding.json(followUps), nextCommentNumber,
            try delivery.map(StateCoding.json), lastSentMessage, lastSentAt)
    }

    /// Also forgets Claude's replies, which only mean something next to this review's threads.
    static func delete(for target: ReviewTarget, in db: Database = .shared) {
        try? db.execute("DELETE FROM reviews WHERE review_key = ?", target.storageKey)
        db.notifyChanged()
    }
}

/// Local state for a GitHub draft with no trial record: last reviewed head and unpublished title/body edits.
struct PullRequestState: Hashable, Sendable {
    var reviewedHead: String?
    var title: String?
    var body: String?
    var conversationSeenAt: Date?   // when the user last looked at the PR's conversation
    var reviewers: [String]?        // chosen while a draft, requested when it is marked ready
    var notes: String?              // the published trial's, for the user only
    var sessionId: String?          // the published trial's Claude session
    var threadId: String?           // and the T3 thread it ran in

    static func load(repo: String, number: Int, in db: Database = .shared) -> PullRequestState {
        let rows = try? db.query("SELECT * FROM pull_requests WHERE repo = ? AND number = ?", repo, number)
        guard let row = rows?.first else { return PullRequestState() }
        return PullRequestState(
            reviewedHead: row.string("reviewed_head"), title: row.string("title"), body: row.string("body"),
            conversationSeenAt: row.date("conversation_seen_at"), reviewers: row.json([String].self, "reviewers"),
            notes: row.string("notes"), sessionId: row.string("session_id"), threadId: row.string("thread_id"))
    }

    /// The commit the user last reviewed, for every PR reviewed.
    static func reviewedHeads(in db: Database = .shared) -> [PullRequestRef: String] {
        let rows = (try? db.query("SELECT repo, number, reviewed_head FROM pull_requests WHERE reviewed_head IS NOT NULL")) ?? []
        var heads: [PullRequestRef: String] = [:]
        for row in rows {
            guard let repo = row.string("repo"), let number = row.int("number") else { continue }
            heads[PullRequestRef(repo: repo, number: number)] = row.string("reviewed_head")
        }
        return heads
    }

    func save(repo: String, number: Int, in db: Database = .shared) throws {
        try db.execute(
            """
            INSERT INTO pull_requests (repo, number, reviewed_head, title, body, conversation_seen_at, reviewers, notes,
                session_id, thread_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (repo, number) DO UPDATE SET reviewed_head = excluded.reviewed_head, title = excluded.title,
                body = excluded.body, conversation_seen_at = excluded.conversation_seen_at, reviewers = excluded.reviewers,
                notes = excluded.notes, session_id = excluded.session_id, thread_id = excluded.thread_id
            """,
            repo, number, reviewedHead, title, body, conversationSeenAt, try reviewers.map(StateCoding.json), notes,
            sessionId, threadId)
    }

    /// Once published or discarded, only the notes and who wrote it still matter.
    static func forgetDraft(repo: String, number: Int, in db: Database = .shared) {
        let state = load(repo: repo, number: number, in: db)
        let kept = PullRequestState(notes: state.notes, sessionId: state.sessionId, threadId: state.threadId)
        delete(repo: repo, number: number, in: db)
        if kept != PullRequestState() { try? kept.save(repo: repo, number: number, in: db) }
    }

    static func delete(repo: String, number: Int, in db: Database = .shared) {
        try? db.execute("DELETE FROM pull_requests WHERE repo = ? AND number = ?", repo, number)
    }
}

extension ReviewTarget {
    /// "trial_<id>", or "owner_name_<n>" for a PR: the review's key, which `lgtm reply` takes.
    var storageKey: String {
        switch self {
        case .trial(let id): "trial_\(id)"
        case .pullRequest(let ref): "\(ref.repo.replacingOccurrences(of: "/", with: "_"))_\(ref.number)"
        }
    }

    /// The link that opens this review in LGTM.
    var link: DeepLink {
        switch self {
        case .trial(let id): .trial(id)
        case .pullRequest(let ref): .pullRequest(ref)
        }
    }
}
