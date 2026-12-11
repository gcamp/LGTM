import Foundation

typealias TrialID = String

/// A branch Claude finished locally that has not been published as a ready PR.
/// Persisted as JSON in ~/.prdesk/trials/<id>.json; see claude/local-pr/SKILL.md.
struct LocalTrial: Codable, Identifiable, Hashable {
    var id: TrialID
    var repoPath: String        // main checkout of the repo
    var worktreePath: String    // where the branch is checked out
    var branch: String
    var baseRef: String         // e.g. "origin/main"
    var title: String
    var body: String
    var sessionId: String?      // Claude Code session that produced it
    var draftPRNumber: Int?     // set when the trial mirrors an existing GitHub draft
    var reviewedHead: String?   // commit the user last reviewed, for the "since last review" diff
    var createdAt: Date
}

enum PRSection: String, Codable, CaseIterable {
    case draft, ciFailing, changesRequested, awaitingReview, readyToMerge

    var title: String {
        switch self {
        case .draft: "Draft on GitHub"
        case .ciFailing: "CI failing"
        case .changesRequested: "Changes requested"
        case .awaitingReview: "Awaiting review"
        case .readyToMerge: "Ready to merge"
        }
    }

    var needsAttention: Bool {
        self == .ciFailing || self == .changesRequested || self == .readyToMerge
    }
}

/// An open PR authored by the user, from GitHub.
struct RemotePR: Codable, Identifiable, Hashable {
    var id: String { "\(repo)#\(number)" }
    var repo: String            // "owner/name"
    var number: Int
    var title: String
    var url: URL
    var headRef: String
    var isDraft: Bool
    var section: PRSection
    var updatedAt: Date
    var hasConflicts = false
}

/// What a review window shows: a local trial, or a GitHub draft PR reviewed the same way.
enum ReviewTarget: Codable, Hashable {
    case trial(TrialID)
    case pullRequest(repo: String, number: Int)
}
