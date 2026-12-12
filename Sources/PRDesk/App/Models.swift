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
    var draftPRRepo: String?    // "owner/name" of that draft; older records lack it
    var reviewedHead: String?   // commit the user last reviewed, for the "since last review" diff
    var projectId: ProjectID?   // project this trial belongs to; nil for records written before projects
    var createdAt: Date

    /// "owner/name#n" (lowercased) of the mirrored draft, the same form as `RemotePR.draftKey`.
    var draftKey: String? {
        guard let draftPRNumber, let draftPRRepo else { return nil }
        return "\(draftPRRepo.lowercased())#\(draftPRNumber)"
    }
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
    var draftKey: String { "\(repo.lowercased())#\(number)" }
    var repo: String            // "owner/name"
    var number: Int
    var title: String
    var url: URL
    var headRef: String
    var isDraft: Bool
    var section: PRSection
    var updatedAt: Date
    var hasConflicts = false
    var headOid: String?
    var changesRequestedAt: Date?   // newest outstanding CHANGES_REQUESTED review
    var handled = false             // user marked the changes-requested review as dealt with
    var baseRef: String?            // branch the PR merges into
    var checksFailed = false        // also set on drafts, whose section hides CI
    var isBehind = false            // the base has commits the branch lacks
    var hasReviewFeedback = false   // any review or review thread

    var needsAttention: Bool { section.needsAttention && !handled }
}

/// What a review window shows: a local trial, or a GitHub draft PR reviewed the same way.
enum ReviewTarget: Codable, Hashable {
    case trial(TrialID)
    case pullRequest(repo: String, number: Int)
}

typealias ProjectID = String

/// A body of work, usually one session's batch of PRs plus their follow-ups.
/// Persisted at ~/.prdesk/projects/<id>/project.json, with its shared notes in NOTES.md beside it.
struct Project: Codable, Identifiable, Hashable {
    var id: ProjectID               // slug, also the directory name
    var name: String
    var createdAt: Date
    var sessionIds: [String] = []   // Claude Code sessions that worked on it
    var trialIds: [TrialID] = []
    var pullRequests: [String] = [] // "owner/name#n", lowercased like RemotePR.draftKey
    var archived: Bool = false
}
