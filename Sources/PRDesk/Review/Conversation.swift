import Foundation
import Observation

/// The two views of a review, like GitHub's tabs: the PR's conversation, or the diff with its comments.
enum ReviewPane: String, CaseIterable, Identifiable, Sendable {
    case conversation, changes

    var id: String { rawValue }

    var title: String {
        switch self {
        case .conversation: "Conversation"
        case .changes: "Changes"
        }
    }

    /// A local trial isn't a PR yet, so it opens on its diff; every GitHub PR, draft or not, on its conversation.
    static func defaultPane(for target: ReviewTarget) -> ReviewPane {
        switch target {
        case .trial: .changes
        case .pullRequest: .conversation
        }
    }

    /// The user's pick for this review if any, else the default; always Changes when there is no PR to talk about.
    static func resolve(for target: ReviewTarget, hasConversation: Bool, chosen: ReviewPane?) -> ReviewPane {
        guard hasConversation else { return .changes }
        return chosen ?? defaultPane(for: target)
    }
}

/// A GitHub PR by repo and number.
struct PullRequestRef: Hashable, Sendable {
    var repo: String            // "owner/name"
    var number: Int
}

/// Someone on GitHub; bots are drawn more quietly.
struct GitHubActor: Encodable, Hashable, Sendable {
    var login: String
    var isBot: Bool
    var avatarURL: String?

    static func isBot(login: String, typename: String?) -> Bool {
        typename == "Bot" || login.hasSuffix("[bot]")
    }
}

struct ConversationComment: Encodable, Hashable, Sendable {
    var id: String
    var author: GitHubActor
    var body: String
    var at: Date
    var url: String?
}

/// An inline review thread, or the part of one a single review added.
struct ConversationThread: Encodable, Hashable, Sendable {
    var id: String
    var path: String
    var line: Int?
    var isResolved: Bool
    var isOutdated: Bool
    var hunk: [String]          // the last lines of the diff hunk, ending at the commented line
    var comments: [ConversationComment]
    /// Set when the comments reply to a thread another review started: its first comment, for context.
    var replyTo: ConversationComment?
}

struct CommitEntry: Encodable, Hashable, Sendable {
    var oid: String
    var headline: String
    var url: String?
    var at: Date
}

/// One entry of the PR's timeline.
struct TimelineItem: Encodable, Hashable, Identifiable, Sendable {
    enum Kind: String, Encodable, Sendable {
        case review, comment, threadComments, commits
        case reviewRequested, readyForReview, convertedToDraft, merged, closed, reopened, forcePushed, labeled
    }

    var id: String
    var kind: Kind
    var at: Date
    var actor: GitHubActor?
    var url: String?
    var body = ""
    var verdict: String?                        // a review's state: APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED
    var threads: [ConversationThread] = []
    var commits: [CommitEntry] = []             // newest first
    var detail: String?                         // the reviewer requested, the label, "abc1234 → def5678"
    var color: String?                          // a label's hex color
}

enum CheckState: String, Encodable, Sendable, Comparable {
    case failed, pending, passed, skipped

    /// Check runs report `conclusion` once completed, status contexts a `state`.
    init(_ value: String) {
        switch value {
        case "SUCCESS": self = .passed
        case "FAILURE", "ERROR", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE": self = .failed
        case "SKIPPED", "NEUTRAL", "STALE": self = .skipped
        default: self = .pending
        }
    }

    private var order: Int {
        switch self {
        case .failed: 0
        case .pending: 1
        case .passed: 2
        case .skipped: 3
        }
    }

    static func < (lhs: CheckState, rhs: CheckState) -> Bool { lhs.order < rhs.order }
}

struct CheckEntry: Encodable, Hashable, Sendable {
    var name: String
    var state: CheckState
    var url: String?
}

/// A reviewer and where they stand: their latest review's state, or REQUESTED while a review is asked of them.
struct ReviewerVerdict: Encodable, Hashable, Sendable {
    var reviewer: GitHubActor
    var verdict: String
}

struct PRLabel: Encodable, Hashable, Sendable {
    var name: String
    var color: String
}

/// What GitHub knows about a PR's discussion: the timeline newest first, plus the summary the inspector shows.
struct PRConversation: Encodable, Hashable, Sendable {
    var url: String
    var updatedAt: Date
    var viewer: String
    var state: String               // OPEN, MERGED or CLOSED
    var isDraft: Bool
    var mergeable: String           // MERGEABLE, CONFLICTING or UNKNOWN
    var mergeStateStatus: String?
    var reviewDecision: String?
    var author: GitHubActor?
    var labels: [PRLabel] = []
    var reviewers: [ReviewerVerdict] = []
    var checksState: String?
    var checks: [CheckEntry] = []   // failing first
    var items: [TimelineItem] = []  // newest first
    var unresolvedThreads = 0

    var hasChangesRequested: Bool { reviewDecision == "CHANGES_REQUESTED" }
    var checksFailing: Bool { checksState == "FAILURE" || checksState == "ERROR" }
}

/// What the page's timeline shows for one review; dates go to the page as milliseconds.
struct ConversationDocument: Encodable, Equatable {
    var key: String
    var conversation: PRConversation?
    var seenBefore: Date?           // items after this, by others, get the unseen dot
    var loading: Bool
    var error: String?
}

/// Visiting a review's conversation: a new review, or switching to the Conversation view.
struct ConversationVisit: Equatable {
    var ref: PullRequestRef?
    var pane: ReviewPane
}

/// A review's GitHub conversation: fetched on selection, kept until the PR list reports a newer update.
@MainActor
@Observable
final class ConversationModel {
    private(set) var conversation: PRConversation?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    /// When the user last looked at this conversation before the current visit.
    private(set) var seenBefore: Date?

    func load(_ ref: PullRequestRef) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            conversation = try await ConversationClient.fetch(ref)
            errorMessage = nil
        } catch {
            errorMessage = GitHubClient.describe(error)
        }
    }

    /// Fetches unless the cached copy is at least as new as the PR list's `updatedAt`.
    func loadIfStale(_ ref: PullRequestRef, updatedAt: Date?) async {
        if let conversation, updatedAt.map({ $0 <= conversation.updatedAt }) ?? true { return }
        await load(ref)
    }

    /// A poll reported a newer update, or CI changing, which doesn't move `updatedAt`.
    func isStale(comparedWith pr: RemotePR?) -> Bool {
        guard let conversation, let pr, !isLoading else { return false }
        return pr.updatedAt > conversation.updatedAt || pr.checksFailed != conversation.checksFailing
    }

    /// Starts a visit: dots stay on what is newer than the previous visit until the next one.
    func beginVisit(_ ref: PullRequestRef) {
        seenBefore = PullRequestState.load(repo: ref.repo, number: ref.number).conversationSeenAt
        markSeen(ref)
    }

    func markSeen(_ ref: PullRequestRef) {
        var state = PullRequestState.load(repo: ref.repo, number: ref.number)
        state.conversationSeenAt = .now
        try? state.save(repo: ref.repo, number: ref.number)
    }

    func document(key: String) -> ConversationDocument {
        ConversationDocument(
            key: key, conversation: conversation, seenBefore: seenBefore, loading: isLoading && conversation == nil,
            error: conversation == nil ? errorMessage : nil)
    }
}
