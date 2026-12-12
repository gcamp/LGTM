import Foundation

typealias TrialID = String

/// A branch Claude finished locally that has not been published as a ready PR.
/// Persisted as JSON in ~/.lgtm/trials/<id>.json; see claude/local-pr/SKILL.md.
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
    var reviewers: [String]? = nil                      // logins or "org/team", requested on Publish
    var suggestedReviewers: [SuggestedReviewer]? = nil  // Claude's picks, written with the record

    /// "owner/name#n" (lowercased) of the mirrored draft, the same form as `RemotePR.draftKey`.
    var draftKey: String? {
        guard let draftPRNumber, let draftPRRepo else { return nil }
        return "\(draftPRRepo.lowercased())#\(draftPRNumber)"
    }
}

/// A reviewer Claude proposes for a trial, with why in one line.
struct SuggestedReviewer: Codable, Hashable, Sendable {
    var login: String
    var reason: String?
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
/// Persisted at ~/.lgtm/projects/<id>/project.json, with its shared notes in NOTES.md beside it.
struct Project: Codable, Identifiable, Hashable {
    var id: ProjectID               // slug, also the directory name
    var name: String
    var createdAt: Date
    var sessionIds: [String] = []   // Claude Code sessions that worked on it
    var trialIds: [TrialID] = []
    var pullRequests: [String] = [] // "owner/name#n", lowercased like RemotePR.draftKey
    var archived: Bool = false
    /// Trial ids and PR keys moved out, so its sessions no longer pull them back in.
    var detached: [String] = []
}

extension Project {
    /// Sessions write project.json with jq, so every list may be missing.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(ProjectID.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? id
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
        sessionIds = try container.decodeIfPresent([String].self, forKey: .sessionIds) ?? []
        trialIds = try container.decodeIfPresent([TrialID].self, forKey: .trialIds) ?? []
        pullRequests = (try container.decodeIfPresent([String].self, forKey: .pullRequests) ?? []).map { $0.lowercased() }
        archived = try container.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        detached = try container.decodeIfPresent([String].self, forKey: .detached) ?? []
    }
}

/// Something a project groups: a local trial or a GitHub PR, by trial id or "owner/name#n" key.
enum ProjectMember: Hashable, Sendable {
    case trial(TrialID)
    case pullRequest(String)

    var key: String {
        switch self {
        case .trial(let id): id
        case .pullRequest(let key): key
        }
    }
}

/// A sidebar row: a local trial or one of the user's open PRs.
enum ProjectItem: Hashable, Identifiable {
    case trial(LocalTrial)
    case pullRequest(RemotePR)

    var id: ReviewTarget { target }

    var target: ReviewTarget {
        switch self {
        case .trial(let trial): .trial(trial.id)
        case .pullRequest(let pr): .pullRequest(repo: pr.repo, number: pr.number)
        }
    }

    var member: ProjectMember {
        switch self {
        case .trial(let trial): .trial(trial.id)
        case .pullRequest(let pr): .pullRequest(pr.draftKey)
        }
    }

    var title: String {
        switch self {
        case .trial(let trial): trial.title
        case .pullRequest(let pr): pr.title
        }
    }

    /// When it last moved: a trial's registration, a PR's last update.
    var date: Date {
        switch self {
        case .trial(let trial): trial.createdAt
        case .pullRequest(let pr): pr.updatedAt
        }
    }
}

/// A project and the items it holds right now, for the sidebar and the project page.
struct ProjectGroup: Hashable, Identifiable {
    var project: Project
    var items: [ProjectItem]
    var id: ProjectID { project.id }

    var lastActivity: Date { items.map(\.date).max().map { max($0, project.createdAt) } ?? project.createdAt }
}

/// The sidebar's layout: projects, most recently active first, then the items in none.
struct SidebarGrouping: Hashable {
    var groups: [ProjectGroup] = []
    var loose: [ProjectItem] = []
}

/// Items one session made that are in no project, offered as a project the user can accept or dismiss.
struct ProjectSuggestion: Hashable, Identifiable {
    var sessionId: String
    var name: String
    var members: [ProjectMember]
    var id: String { sessionId }
}
