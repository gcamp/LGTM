@_exported import LGTMTypes
import Foundation

public typealias TrialID = String

/// A branch Claude finished locally that has not been published as a ready PR, registered with `lgtm trial register`.
public struct LocalTrial: Codable, Identifiable, Hashable, Sendable {
    public var id: TrialID
    public var repoPath: String        // main checkout of the repo
    public var worktreePath: String    // where the branch is checked out
    public var branch: String
    public var baseRef: String         // e.g. "origin/main"
    public var title: String
    public var body: String
    public var sessionId: String?      // Claude Code session that produced it
    public var threadId: String?       // the T3 Code thread that session ran in, if any
    public var draftPRNumber: Int?     // set when the trial mirrors an existing GitHub draft
    public var draftPRRepo: String?    // "owner/name" of that draft, when known
    public var reviewedHead: String?   // commit the user last reviewed, for the "since last review" diff
    public var projectId: ProjectID?
    public var createdAt: Date
    public var reviewers: [String]?                     // logins or "org/team", requested on Publish
    public var suggestedReviewers: [SuggestedReviewer]? // Claude's picks, written at registration
    public var priority: TrialPriority?
    public var notes: String?          // Markdown for the user only, never published

    public init(
        id: TrialID, repoPath: String, worktreePath: String, branch: String, baseRef: String, title: String, body: String,
        sessionId: String? = nil, draftPRNumber: Int? = nil, draftPRRepo: String? = nil, reviewedHead: String? = nil,
        projectId: ProjectID? = nil, createdAt: Date, reviewers: [String]? = nil, suggestedReviewers: [SuggestedReviewer]? = nil,
        priority: TrialPriority? = nil, notes: String? = nil, threadId: String? = nil
    ) {
        self.id = id
        self.repoPath = repoPath
        self.worktreePath = worktreePath
        self.branch = branch
        self.baseRef = baseRef
        self.title = title
        self.body = body
        self.sessionId = sessionId
        self.draftPRNumber = draftPRNumber
        self.draftPRRepo = draftPRRepo
        self.reviewedHead = reviewedHead
        self.projectId = projectId
        self.createdAt = createdAt
        self.reviewers = reviewers
        self.suggestedReviewers = suggestedReviewers
        self.priority = priority
        self.notes = notes
        self.threadId = threadId
    }

    /// The GitHub draft this trial mirrors, when recorded.
    public var draftPullRequest: PullRequestRef? {
        guard let draftPRNumber, let draftPRRepo else { return nil }
        return PullRequestRef(repo: draftPRRepo, number: draftPRNumber)
    }

    /// "<repo folder>-<branch>", with every character outside `A-Za-z0-9._-` turned into "-".
    public static func id(repoPath: String, branch: String) -> TrialID {
        let safe = String(branch.unicodeScalars.map { scalar -> Character in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "._-".unicodeScalars.contains(scalar))
                ? Character(scalar) : "-"
        })
        return "\(URL(fileURLWithPath: repoPath).lastPathComponent)-\(safe)"
    }
}

/// A reviewer Claude proposes for a trial, with why in one line.
public struct SuggestedReviewer: Codable, Hashable, Sendable {
    public var login: String
    public var reason: String?

    public init(login: String, reason: String? = nil) {
        self.login = login
        self.reason = reason
    }
}

/// What `lgtm trial register` knows about a branch; nil fields keep what an earlier registration recorded.
public struct TrialRegistration: Hashable, Sendable {
    public var repoPath: String
    public var worktreePath: String
    public var branch: String
    public var baseRef: String
    public var title: String?
    public var body: String?
    public var sessionId: String?
    public var draftPRNumber: Int?
    public var draftPRRepo: String?
    public var suggestedReviewers: [SuggestedReviewer]?
    public var priority: TrialPriority?
    public var notes: String?          // empty clears them
    public var threadId: String?       // the T3 Code thread `sessionId` runs in

    public init(
        repoPath: String, worktreePath: String, branch: String, baseRef: String, title: String? = nil, body: String? = nil,
        sessionId: String? = nil, draftPRNumber: Int? = nil, draftPRRepo: String? = nil, suggestedReviewers: [SuggestedReviewer]? = nil,
        priority: TrialPriority? = nil, notes: String? = nil, threadId: String? = nil
    ) {
        self.repoPath = repoPath
        self.worktreePath = worktreePath
        self.branch = branch
        self.baseRef = baseRef
        self.title = title
        self.body = body
        self.sessionId = sessionId
        self.draftPRNumber = draftPRNumber
        self.draftPRRepo = draftPRRepo
        self.suggestedReviewers = suggestedReviewers
        self.priority = priority
        self.notes = notes
        self.threadId = threadId
    }

    public var id: TrialID { LocalTrial.id(repoPath: repoPath, branch: branch) }
}

public enum TrialError: Error, CustomStringConvertible, Equatable {
    case notFound(TrialID)
    case missingTitle(TrialID)

    public var description: String {
        switch self {
        case .notFound(let id): "No trial \(id). `lgtm trial list` shows the registered ones."
        case .missingTitle(let id): "\(id) is a new trial, so it needs a --title."
        }
    }
}

/// The `trials` table.
public enum TrialRecords {
    /// Newest first.
    public static func all(in db: Database = .shared) throws -> [LocalTrial] {
        try db.query("SELECT * FROM trials ORDER BY created_at DESC, id").map(trial)
    }

    public static func list(session: String?, in db: Database = .shared) throws -> [LocalTrial] {
        guard let session else { return try all(in: db) }
        return try db.query("SELECT * FROM trials WHERE session_id = ? ORDER BY created_at DESC, id", session).map(trial)
    }

    public static func record(_ id: TrialID, in db: Database = .shared) throws -> LocalTrial? {
        try db.query("SELECT * FROM trials WHERE id = ?", id).first.map(trial)
    }

    public static func save(_ trial: LocalTrial, in db: Database = .shared) throws {
        try insertOrUpdate(trial, in: db)
        db.notifyChanged()
    }

    public static func delete(_ id: TrialID, in db: Database = .shared) throws {
        try db.execute("DELETE FROM trials WHERE id = ?", id)
        db.notifyChanged()
    }

    /// Creates the trial, or updates the one this branch already has while keeping its createdAt, reviewed head,
    /// project and the reviewers the user picked.
    @discardableResult
    public static func register(_ registration: TrialRegistration, at now: Date = .now, in db: Database = .shared) throws -> LocalTrial {
        let trial = try db.transaction {
            let id = registration.id
            var trial: LocalTrial
            if let existing = try record(id, in: db) {
                trial = existing
                trial.repoPath = registration.repoPath
                trial.worktreePath = registration.worktreePath
                trial.branch = registration.branch
                trial.baseRef = registration.baseRef
            } else {
                guard let title = registration.title, !title.isEmpty else { throw TrialError.missingTitle(id) }
                trial = LocalTrial(
                    id: id, repoPath: registration.repoPath, worktreePath: registration.worktreePath, branch: registration.branch,
                    baseRef: registration.baseRef, title: title, body: "", createdAt: now)
            }
            if let title = registration.title, !title.isEmpty { trial.title = title }
            if let body = registration.body { trial.body = body }
            // The thread belongs to its session, so a new session never keeps the old one's.
            if let sessionId = registration.sessionId {
                if sessionId != trial.sessionId || registration.threadId != nil { trial.threadId = registration.threadId }
                trial.sessionId = sessionId
            }
            if let number = registration.draftPRNumber {
                trial.draftPRNumber = number
                trial.draftPRRepo = registration.draftPRRepo ?? trial.draftPRRepo
            }
            if let suggested = registration.suggestedReviewers { trial.suggestedReviewers = suggested }
            if let priority = registration.priority { trial.priority = priority }
            if let notes = registration.notes { trial.notes = notes.isEmpty ? nil : notes }
            try insertOrUpdate(trial, in: db)
            return trial
        }
        db.notifyChanged()
        return trial
    }

    /// Changes a registered trial's title, body, base, GitHub draft, priority or notes, as Claude does after a review.
    /// Nil keeps a field; `.some(nil)` clears the priority and empty notes clear them.
    @discardableResult
    public static func update(
        _ id: TrialID, title: String? = nil, body: String? = nil, baseRef: String? = nil, draftPRNumber: Int? = nil,
        draftPRRepo: String? = nil, priority: TrialPriority?? = nil, notes: String? = nil, in db: Database = .shared
    ) throws -> LocalTrial {
        let trial = try db.transaction {
            guard var trial = try record(id, in: db) else { throw TrialError.notFound(id) }
            if let title, !title.isEmpty { trial.title = title }
            if let body { trial.body = body }
            if let baseRef, !baseRef.isEmpty { trial.baseRef = baseRef }
            if let draftPRNumber {
                trial.draftPRNumber = draftPRNumber
                trial.draftPRRepo = draftPRRepo ?? trial.draftPRRepo
            }
            if let priority { trial.priority = priority }
            if let notes { trial.notes = notes.isEmpty ? nil : notes }
            try insertOrUpdate(trial, in: db)
            return trial
        }
        db.notifyChanged()
        return trial
    }

    static func insertOrUpdate(_ trial: LocalTrial, in db: Database) throws {
        try db.execute(
            """
            INSERT INTO trials (id, repo_path, worktree_path, branch, base_ref, title, body, session_id, draft_pr_number,
                draft_pr_repo, reviewed_head, project_id, created_at, reviewers, suggested_reviewers, priority, notes, thread_id)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (id) DO UPDATE SET repo_path = excluded.repo_path, worktree_path = excluded.worktree_path,
                branch = excluded.branch, base_ref = excluded.base_ref, title = excluded.title, body = excluded.body,
                session_id = excluded.session_id, draft_pr_number = excluded.draft_pr_number,
                draft_pr_repo = excluded.draft_pr_repo, reviewed_head = excluded.reviewed_head,
                project_id = excluded.project_id, created_at = excluded.created_at, reviewers = excluded.reviewers,
                suggested_reviewers = excluded.suggested_reviewers, priority = excluded.priority,
                notes = excluded.notes, thread_id = excluded.thread_id
            """,
            trial.id, trial.repoPath, trial.worktreePath, trial.branch, trial.baseRef, trial.title, trial.body, trial.sessionId,
            trial.draftPRNumber, trial.draftPRRepo, trial.reviewedHead, trial.projectId, trial.createdAt,
            try trial.reviewers.map(StateCoding.json), try trial.suggestedReviewers.map(StateCoding.json),
            trial.priority?.rawValue, trial.notes, trial.threadId)
    }

    private static func trial(_ row: Row) -> LocalTrial {
        LocalTrial(
            id: row.string("id") ?? "", repoPath: row.string("repo_path") ?? "", worktreePath: row.string("worktree_path") ?? "",
            branch: row.string("branch") ?? "", baseRef: row.string("base_ref") ?? "", title: row.string("title") ?? "",
            body: row.string("body") ?? "", sessionId: row.string("session_id"), draftPRNumber: row.int("draft_pr_number"),
            draftPRRepo: row.string("draft_pr_repo"), reviewedHead: row.string("reviewed_head"),
            projectId: row.string("project_id"), createdAt: row.date("created_at") ?? .distantPast,
            reviewers: row.json([String].self, "reviewers"),
            suggestedReviewers: row.json([SuggestedReviewer].self, "suggested_reviewers"),
            priority: row.string("priority").flatMap(TrialPriority.init(rawValue:)), notes: row.string("notes"),
            threadId: row.string("thread_id"))
    }
}
