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

/// A `claude --bg` session PRDesk started or resumed for a review.
struct BackgroundRun: Codable, Hashable, Sendable {
    var jobId: String           // the short id `claude attach/logs/stop` take
    var sessionId: String?
    var directory: String
    var resumed: Bool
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
}

/// The review for a target, kept in ~/.lgtm/reviews: pending and sent comments (threads), follow-ups and delivery.
struct ReviewDraft: Codable, Hashable, Sendable {
    var comments: [ReviewComment] = []
    var overallComment: String = ""
    var followUps: [FollowUp] = []
    var nextCommentNumber: Int = 1
    var delivery: DeliveryRecord?
    var lastSentMessage: String?
    var lastSentAt: Date?

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        comments = try container.decodeIfPresent([ReviewComment].self, forKey: .comments) ?? []
        overallComment = try container.decodeIfPresent(String.self, forKey: .overallComment) ?? ""
        followUps = try container.decodeIfPresent([FollowUp].self, forKey: .followUps) ?? []
        nextCommentNumber = try container.decodeIfPresent(Int.self, forKey: .nextCommentNumber) ?? 1
        delivery = try container.decodeIfPresent(DeliveryRecord.self, forKey: .delivery)
        lastSentMessage = try container.decodeIfPresent(String.self, forKey: .lastSentMessage)
        lastSentAt = try container.decodeIfPresent(Date.self, forKey: .lastSentAt)
    }

    var pendingComments: [ReviewComment] { comments.filter { !$0.isSent } }
    var pendingFollowUps: [FollowUp] { followUps.filter { $0.sentAt == nil } }
    var pendingCount: Int { pendingComments.count + pendingFollowUps.count }

    var hasPendingOverall: Bool { !overallComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    static func load(for target: ReviewTarget) -> ReviewDraft {
        StateCoding.load(ReviewDraft.self, from: url(for: target)) ?? ReviewDraft()
    }

    func save(for target: ReviewTarget) throws {
        try StateCoding.save(self, to: Self.url(for: target))
    }

    /// Also forgets Claude's replies, which only mean something next to this review's threads.
    static func delete(for target: ReviewTarget) {
        try? FileManager.default.removeItem(at: url(for: target))
        try? FileManager.default.removeItem(at: PRDeskPaths.replies(for: target.storageKey))
    }

    private static func url(for target: ReviewTarget) -> URL {
        PRDeskPaths.reviews.appendingPathComponent("\(target.storageKey).json")
    }
}

/// Local state for a GitHub draft with no registry record: last reviewed head and unpublished title/body edits.
struct PullRequestState: Codable, Hashable, Sendable {
    var reviewedHead: String?
    var title: String?
    var body: String?
    var conversationSeenAt: Date?   // when the user last looked at the PR's conversation
    var reviewers: [String]?        // chosen while a draft, requested when it is marked ready

    static func load(repo: String, number: Int) -> PullRequestState {
        StateCoding.load(PullRequestState.self, from: url(repo: repo, number: number)) ?? PullRequestState()
    }

    func save(repo: String, number: Int) throws {
        try StateCoding.save(self, to: Self.url(repo: repo, number: number))
    }

    static func delete(repo: String, number: Int) {
        try? FileManager.default.removeItem(at: url(repo: repo, number: number))
    }

    private static func url(repo: String, number: Int) -> URL {
        PRDeskPaths.pullRequests.appendingPathComponent("\(PRDeskPaths.pullRequestKey(repo: repo, number: number)).json")
    }
}

extension ReviewTarget {
    var storageKey: String {
        switch self {
        case .trial(let id): "trial_\(id)"
        case .pullRequest(let repo, let number): PRDeskPaths.pullRequestKey(repo: repo, number: number)
        }
    }
}
