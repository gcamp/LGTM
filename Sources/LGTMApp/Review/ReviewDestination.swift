import Foundation

/// Where a review's new line comments go: the Claude session working on the branch, or GitHub as a PR review.
enum ReviewDestination: String, CaseIterable, Identifiable, Sendable {
    case claude, github

    var id: String { rawValue }

    var title: String {
        switch self {
        case .claude: "Claude"
        case .github: "GitHub"
        }
    }

    /// The send button's label.
    var sendTitle: String {
        switch self {
        case .claude: "Send to Claude"
        case .github: "Submit Review"
        }
    }

    /// A trial only has Claude; a PR the user wrote or Claude works on goes to Claude; someone else's to GitHub.
    static func defaultFor(isPullRequest: Bool, viewerDidAuthor: Bool?, hasSession: Bool) -> ReviewDestination {
        guard isPullRequest, !hasSession else { return .claude }
        return viewerDidAuthor == false ? .github : .claude
    }

    /// The user's pick for a review, remembered per target.
    static func chosen(for target: ReviewTarget) -> ReviewDestination? {
        let picks = UserDefaults.standard.dictionary(forKey: Preferences.reviewDestinationsKey) as? [String: String]
        return picks?[target.storageKey].flatMap(ReviewDestination.init(rawValue:))
    }

    static func remember(_ destination: ReviewDestination, for target: ReviewTarget) {
        var picks = UserDefaults.standard.dictionary(forKey: Preferences.reviewDestinationsKey) as? [String: String] ?? [:]
        picks[target.storageKey] = destination.rawValue
        UserDefaults.standard.set(picks, forKey: Preferences.reviewDestinationsKey)
    }
}

/// Whether Claude may change the branch for a review, or only answer it.
enum ClaudeAccess: String, CaseIterable, Identifiable, Sendable {
    case readOnly, edit

    var id: String { rawValue }

    /// The user's own work gets fixes; someone else's PR, as in the inbox, only gets answers.
    static func defaultFor(viewerDidAuthor: Bool?) -> ClaudeAccess {
        viewerDidAuthor == false ? .readOnly : .edit
    }

    /// The user's pick for a review, remembered per target.
    static func chosen(for target: ReviewTarget) -> ClaudeAccess? {
        let picks = UserDefaults.standard.dictionary(forKey: Preferences.claudeAccessKey) as? [String: String]
        return picks?[target.storageKey].flatMap(ClaudeAccess.init(rawValue:))
    }

    static func remember(_ access: ClaudeAccess, for target: ReviewTarget) {
        var picks = UserDefaults.standard.dictionary(forKey: Preferences.claudeAccessKey) as? [String: String] ?? [:]
        picks[target.storageKey] = access.rawValue
        UserDefaults.standard.set(picks, forKey: Preferences.claudeAccessKey)
    }
}

/// A pending line comment as GitHub's `DraftPullRequestReviewThread`: the new side's lines, or the old side's for
/// removed lines only.
struct DraftReviewThread: Encodable, Hashable, Sendable {
    var path: String
    var line: Int
    var side: String            // RIGHT for the new file, LEFT for removed lines
    var startLine: Int?
    var startSide: String?
    var body: String

    init?(_ comment: ReviewComment) {
        let side: String
        let start: Int
        let end: Int
        if let newStart = comment.newStart {
            (side, start, end) = ("RIGHT", newStart, comment.newEnd ?? newStart)
        } else if let oldStart = comment.oldStart {
            (side, start, end) = ("LEFT", oldStart, comment.oldEnd ?? oldStart)
        } else {
            return nil
        }
        let text = comment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        self.path = comment.path
        self.line = end
        self.side = side
        self.startLine = start == end ? nil : start
        self.startSide = start == end ? nil : side
        self.body = text
    }
}
