import Foundation

public typealias ProjectID = String

/// A body of work, usually one session's batch of PRs plus their follow-ups, with shared notes in
/// Projects/<id>/NOTES.md beside the database.
public struct Project: Codable, Identifiable, Hashable, Sendable {
    public var id: ProjectID               // slug, also the notes folder's name
    public var name: String
    public var createdAt: Date
    public var sessionIds: [String] = []   // Claude Code sessions that worked on it
    public var trialIds: [TrialID] = []
    public var pullRequests: [String] = [] // `PullRequestRef.key`s
    public var archived: Bool = false
    /// Trial ids and PR keys moved out, so its sessions no longer pull them back in.
    public var detached: [String] = []

    public init(
        id: ProjectID, name: String, createdAt: Date, sessionIds: [String] = [], trialIds: [TrialID] = [],
        pullRequests: [String] = [], archived: Bool = false, detached: [String] = []
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.sessionIds = sessionIds
        self.trialIds = trialIds
        self.pullRequests = pullRequests
        self.archived = archived
        self.detached = detached
    }

    /// A directory-safe id from `name`, unique among `taken`.
    public static func slug(for name: String, taken: Set<ProjectID>) -> ProjectID {
        let lowered = name.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }
        let base = String(lowered).split(separator: "-").joined(separator: "-").prefix(40)
        let stem = base.isEmpty ? "project" : String(base)
        var candidate = stem
        var suffix = 2
        while taken.contains(candidate) {
            candidate = "\(stem)-\(suffix)"
            suffix += 1
        }
        return candidate
    }
}

extension [Project] {
    /// The trial's own `projectId`, else a project listing it, else the project its session works in.
    public func holding(_ trial: LocalTrial) -> Project? {
        if let id = trial.projectId, let project = first(where: { $0.id == id }) { return project }
        if let project = first(where: { $0.trialIds.contains(trial.id) }) { return project }
        return trial.sessionId.flatMap { ofSession($0, claiming: trial.id) }
    }

    /// The project a session works in; with `claiming`, skips projects that item was moved out of.
    public func ofSession(_ sessionId: String, claiming key: String? = nil) -> Project? {
        first { $0.sessionIds.contains(sessionId) && !(key.map($0.detached.contains) ?? false) }
    }
}

public enum ProjectError: Error, CustomStringConvertible, Equatable {
    case notFound(ProjectID)
    case idTaken(ProjectID)
    case invalidId(String)
    case invalidPullRequest(String)

    public var description: String {
        switch self {
        case .notFound(let id): "No project \(id). `lgtm project find` looks one up by session or PR."
        case .idTaken(let id): "A project \(id) already exists; join it with `lgtm project join \(id)` or pick another --id."
        case .invalidId(let id): "\(id) isn't a usable project id: use lowercase letters, digits and dashes."
        case .invalidPullRequest(let text): "\(text) isn't a PR; write it as owner/name#123."
        }
    }
}

/// The `projects` and `project_members` tables, and each project's NOTES.md.
public enum ProjectRecords {
    private enum Kind: String, CaseIterable {
        case session, trial, pullRequest, detached
    }

    /// Sorted by id.
    public static func all(in db: Database = .shared) throws -> [Project] {
        let members = try db.query("SELECT project_id, kind, member FROM project_members ORDER BY rowid")
        var byProject: [ProjectID: [Row]] = [:]
        for row in members { byProject[row.string("project_id") ?? "", default: []].append(row) }
        return try db.query("SELECT * FROM projects ORDER BY id").map { project($0, members: byProject[$0.string("id") ?? ""] ?? []) }
    }

    public static func record(_ id: ProjectID, in db: Database = .shared) throws -> Project? {
        guard let row = try db.query("SELECT * FROM projects WHERE id = ?", id).first else { return nil }
        let members = try db.query("SELECT kind, member FROM project_members WHERE project_id = ? ORDER BY rowid", id)
        return project(row, members: members)
    }

    public static func save(_ project: Project, in db: Database = .shared) throws {
        try insertOrUpdate(project, in: db)
        db.notifyChanged()
    }

    /// Removes the record and its snooze; its trials go back to no project. The notes folder is left to the caller.
    public static func delete(_ id: ProjectID, in db: Database = .shared) throws {
        try db.transaction {
            try db.execute("DELETE FROM projects WHERE id = ?", id)
            try db.execute("DELETE FROM snoozes WHERE item_key = ?", SnoozeRecords.projectKey(id))
        }
        db.notifyChanged()
    }

    public static func notesURL(_ id: ProjectID, in db: Database = .shared) -> URL {
        LGTMPaths.projectNotes(id, in: db.folder)
    }

    public static func notesFolder(in db: Database = .shared) -> URL {
        LGTMPaths.projects(in: db.folder)
    }

    /// A new project named `name`, with an id slugged from it unless `id` is given, and NOTES.md holding its heading.
    @discardableResult
    public static func create(
        name: String, id requested: ProjectID? = nil, sessionIds: [String] = [], at now: Date = .now, in db: Database = .shared
    ) throws -> Project {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let projectName = trimmed.isEmpty ? "New project" : trimmed
        if let requested, Project.slug(for: requested, taken: []) != requested { throw ProjectError.invalidId(requested) }
        let project = try db.transaction {
            let taken = Set(try db.query("SELECT id FROM projects").compactMap { $0.string("id") })
            if let requested, taken.contains(requested) { throw ProjectError.idTaken(requested) }
            let id = requested ?? Project.slug(for: projectName, taken: taken)
            let project = Project(id: id, name: projectName, createdAt: now, sessionIds: sessionIds)
            try insertOrUpdate(project, in: db)
            let notes = notesURL(id, in: db)
            try FileManager.default.createDirectory(at: notes.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: notes.path) {
                try Data("# \(projectName)\n".utf8).write(to: notes, options: .atomic)
            }
            return project
        }
        db.notifyChanged()
        return project
    }

    /// Adds sessions, trials and PRs to the project; the trials are tagged with it. Safe to rerun.
    @discardableResult
    public static func join(
        _ id: ProjectID, sessions: [String] = [], trials: [TrialID] = [], pullRequests: [String] = [], in db: Database = .shared
    ) throws -> Project {
        let keys = try pullRequests.map { text in
            guard let key = PullRequestRef.parse(text)?.key else { throw ProjectError.invalidPullRequest(text) }
            return key
        }
        let project = try db.transaction {
            guard var project = try record(id, in: db) else { throw ProjectError.notFound(id) }
            for session in sessions where !session.isEmpty && !project.sessionIds.contains(session) {
                project.sessionIds.append(session)
            }
            for trialId in trials {
                guard var trial = try TrialRecords.record(trialId, in: db) else { throw TrialError.notFound(trialId) }
                if !project.trialIds.contains(trialId) { project.trialIds.append(trialId) }
                trial.projectId = id
                try TrialRecords.insertOrUpdate(trial, in: db)
            }
            for key in keys where !project.pullRequests.contains(key) {
                project.pullRequests.append(key)
            }
            project.detached.removeAll { trials.contains($0) || keys.contains($0) }
            try insertOrUpdate(project, in: db)
            return project
        }
        db.notifyChanged()
        return project
    }

    /// Takes sessions, trials and PRs out of the project, undoing `join`; removed trials and PRs are detached so its
    /// sessions don't pull them back in. Members it doesn't hold are ignored, so it's safe to rerun.
    @discardableResult
    public static func leave(
        _ id: ProjectID, sessions: [String] = [], trials: [TrialID] = [], pullRequests: [String] = [], in db: Database = .shared
    ) throws -> Project {
        let keys = try pullRequests.map { text in
            guard let key = PullRequestRef.parse(text)?.key else { throw ProjectError.invalidPullRequest(text) }
            return key
        }
        let project = try db.transaction {
            guard var project = try record(id, in: db) else { throw ProjectError.notFound(id) }
            project.sessionIds.removeAll { sessions.contains($0) }
            let removed = project.trialIds.filter(trials.contains) + project.pullRequests.filter(keys.contains)
            project.trialIds.removeAll { trials.contains($0) }
            project.pullRequests.removeAll { keys.contains($0) }
            project.detached += removed.filter { !project.detached.contains($0) }
            for trialId in trials {
                guard var trial = try TrialRecords.record(trialId, in: db), trial.projectId == id else { continue }
                trial.projectId = nil
                try TrialRecords.insertOrUpdate(trial, in: db)
            }
            try insertOrUpdate(project, in: db)
            return project
        }
        db.notifyChanged()
        return project
    }

    /// The project `session` works in, else the one holding `pullRequest`.
    public static func find(session: String?, pullRequest: String?, in db: Database = .shared) throws -> Project? {
        let projects = try all(in: db)
        if let session, !session.isEmpty, let project = projects.first(where: { $0.sessionIds.contains(session) }) {
            return project
        }
        guard let pullRequest, let key = PullRequestRef.parse(pullRequest)?.key else { return nil }
        return projects.first { $0.pullRequests.contains(key) }
    }

    private static func insertOrUpdate(_ project: Project, in db: Database) throws {
        try db.transaction {
            try db.execute(
                """
                INSERT INTO projects (id, name, created_at, archived) VALUES (?, ?, ?, ?)
                ON CONFLICT (id) DO UPDATE SET name = excluded.name, created_at = excluded.created_at, archived = excluded.archived
                """,
                project.id, project.name, project.createdAt, project.archived)
            try db.execute("DELETE FROM project_members WHERE project_id = ?", project.id)
            let lists: [(Kind, [String])] = [
                (.session, project.sessionIds), (.trial, project.trialIds), (.pullRequest, project.pullRequests),
                (.detached, project.detached),
            ]
            for (kind, members) in lists {
                for member in members {
                    try db.execute(
                        "INSERT OR IGNORE INTO project_members (project_id, kind, member) VALUES (?, ?, ?)",
                        project.id, kind.rawValue, member)
                }
            }
        }
    }

    private static func project(_ row: Row, members: [Row]) -> Project {
        var project = Project(
            id: row.string("id") ?? "", name: row.string("name") ?? "", createdAt: row.date("created_at") ?? .distantPast,
            archived: row.bool("archived") ?? false)
        for member in members {
            guard let value = member.string("member") else { continue }
            switch member.string("kind").flatMap(Kind.init(rawValue:)) {
            case .session: project.sessionIds.append(value)
            case .trial: project.trialIds.append(value)
            case .pullRequest: project.pullRequests.append(value)
            case .detached: project.detached.append(value)
            case nil: continue
            }
        }
        return project
    }
}
