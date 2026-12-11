import Foundation

/// A line comment anchored to diff rows; row keys are "n<new line>" or "o<old line>" for removed lines.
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

/// The in-progress review for a target, kept in ~/.prdesk/reviews so closing the window loses nothing.
struct ReviewDraft: Codable, Hashable, Sendable {
    var comments: [ReviewComment] = []
    var overallComment: String = ""
    var lastSentMessage: String?
    var lastSentAt: Date?

    static func load(for target: ReviewTarget) -> ReviewDraft {
        StateCoding.load(ReviewDraft.self, from: url(for: target)) ?? ReviewDraft()
    }

    func save(for target: ReviewTarget) throws {
        try StateCoding.save(self, to: Self.url(for: target))
    }

    static func delete(for target: ReviewTarget) {
        try? FileManager.default.removeItem(at: url(for: target))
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
