import Foundation

public enum ReviewGroupRecordError: Error, CustomStringConvertible, Equatable {
    case tooFew
    /// Only `form` can move the reviews itself.
    case acrossProjects([String], canMove: Bool)
    case taken(String, by: String)
    case notFound(String)

    public var description: String {
        switch self {
        case .tooFew: "A group needs at least two reviews."
        case .acrossProjects(let homes, let canMove):
            "A group stays inside one project, or outside all of them, and these are in \(homes.joined(separator: ", ")). "
                + (canMove ? "Pass --project <id> to move them all into one."
                    : "Move them into one first, with `lgtm project leave` and `lgtm project join`.")
        case .taken(let member, let group): "\(member) is already in the group “\(group)”."
        case .notFound(let id): "No group \(id). `lgtm group list` prints them."
        }
    }
}

/// The `review_groups` and `review_group_members` tables. A review is in one group at most.
/// The callers batch these in a transaction and notify.
public enum ReviewGroups {
    /// Oldest first, members in the order they were added.
    public static func all(in db: Database = .shared) throws -> [ReviewGroup] {
        let members = try db.query("SELECT group_id, member FROM review_group_members ORDER BY rowid")
        let byGroup = Dictionary(grouping: members) { $0.string("group_id") ?? "" }
        return try db.query("SELECT id, name FROM review_groups ORDER BY rowid").compactMap { row in
            guard let key = row.string("id"), let id = UUID(uuidString: key), let name = row.string("name") else { return nil }
            return ReviewGroup(id: id, name: name, members: (byGroup[key] ?? []).compactMap { $0.string("member") })
        }
    }

    /// The group with that id, in any case.
    public static func find(_ id: String, in db: Database = .shared) throws -> ReviewGroup {
        guard let group = try all(in: db).first(where: { $0.id.uuidString == id.uppercased() }) else {
            throw ReviewGroupRecordError.notFound(id)
        }
        return group
    }

    public static func create(_ group: ReviewGroup, in db: Database = .shared) throws {
        try db.execute("INSERT INTO review_groups (id, name) VALUES (?, ?)", group.id.uuidString, group.name)
        try add(group.members, to: group.id, in: db)
    }

    /// A new group of trials and PRs for a session or script. With `project`, those outside it move there first.
    public static func form(
        name: String, trials: [TrialID], pullRequests: [String], movingTo project: ProjectID? = nil, in db: Database = .shared
    ) throws -> ReviewGroup {
        let keys = try keys(of: pullRequests)
        let group = try db.transaction {
            let members = unique(trials + keys)
            guard members.count > 1 else { throw ReviewGroupRecordError.tooFew }
            try requireUngrouped(members, in: db)
            let projects = try ProjectRecords.all(in: db)
            let homes = try homes(of: trials, among: projects, in: db)
            if let project {
                for (trial, home) in zip(trials, homes) where home != project {
                    if let home { try ProjectRecords.leave(home, trials: [trial], in: db) }
                    try ProjectRecords.join(project, trials: [trial], in: db)
                }
                for key in keys {
                    for other in projects where other.id != project && other.pullRequests.contains(key) {
                        try ProjectRecords.leave(other.id, pullRequests: [key], in: db)
                    }
                }
                try ProjectRecords.join(project, pullRequests: keys, in: db)
            } else {
                try requireOneProject(homes, pullRequests: keys, among: projects, canMove: true)
            }
            let group = ReviewGroup(name: name, members: members)
            try create(group, in: db)
            return group
        }
        db.notifyChanged()
        return group
    }

    /// Adds trials and PRs to a group for a session or script, under `form`'s rules. Those already in it stay put.
    public static func extend(
        _ id: String, trials: [TrialID], pullRequests: [String], in db: Database = .shared
    ) throws -> ReviewGroup {
        let keys = try keys(of: pullRequests)
        let group = try db.transaction {
            var group = try find(id, in: db)
            let added = unique(trials + keys).filter { !group.members.contains($0) }
            guard !added.isEmpty else { return group }
            try requireUngrouped(added, in: db)
            group.members += added
            let projects = try ProjectRecords.all(in: db)
            let groupKeys = group.members.filter { PullRequestRef.parse($0) != nil }
            let homes = try homes(of: group.members.filter { !groupKeys.contains($0) }, among: projects, in: db)
            try requireOneProject(homes, pullRequests: groupKeys, among: projects, canMove: false)
            try add(added, to: group.id, in: db)
            return group
        }
        db.notifyChanged()
        return group
    }

    private static func keys(of pullRequests: [String]) throws -> [String] {
        try pullRequests.map { text in
            guard let key = PullRequestRef.parse(text)?.key else { throw ProjectError.invalidPullRequest(text) }
            return key
        }
    }

    private static func unique(_ members: [String]) -> [String] {
        var seen: Set<String> = []
        return members.filter { seen.insert($0).inserted }
    }

    private static func requireUngrouped(_ members: [String], in db: Database) throws {
        for group in try all(in: db) {
            if let member = members.first(where: group.members.contains) { throw ReviewGroupRecordError.taken(member, by: group.name) }
        }
    }

    /// The project each trial is in, nil for none.
    private static func homes(of trials: [TrialID], among projects: [Project], in db: Database) throws -> [ProjectID?] {
        try trials.map { id in
            guard let trial = try TrialRecords.record(id, in: db) else { throw TrialError.notFound(id) }
            return projects.holding(trial)?.id
        }
    }

    private static func requireOneProject(
        _ homes: [ProjectID?], pullRequests keys: [String], among projects: [Project], canMove: Bool
    ) throws {
        // A PR no project lists may still be in one through its session, which only the app knows.
        let known = homes + keys.compactMap { key in projects.first { $0.pullRequests.contains(key) }?.id }
        guard Set(known).count < 2 else {
            throw ReviewGroupRecordError.acrossProjects(Set(known.map { $0 ?? "no project" }).sorted(), canMove: canMove)
        }
    }

    /// Takes the members out of any other group.
    public static func add(_ members: [String], to id: ReviewGroup.ID, in db: Database = .shared) throws {
        try remove(members, in: db)
        for member in members {
            try db.execute("INSERT INTO review_group_members (member, group_id) VALUES (?, ?)", member, id.uuidString)
        }
    }

    public static func remove(_ members: [String], in db: Database = .shared) throws {
        for member in members { try db.execute("DELETE FROM review_group_members WHERE member = ?", member) }
    }

    public static func rename(_ id: ReviewGroup.ID, to name: String, in db: Database = .shared) throws {
        try db.execute("UPDATE review_groups SET name = ? WHERE id = ?", name, id.uuidString)
    }

    public static func delete(_ id: ReviewGroup.ID, in db: Database = .shared) throws {
        try db.execute("DELETE FROM review_groups WHERE id = ?", id.uuidString)
    }

    /// The PR a trial became takes its place.
    public static func published(_ trial: TrialID, as key: String, in db: Database = .shared) throws {
        try db.transaction {
            try db.execute("UPDATE OR IGNORE review_group_members SET member = ? WHERE member = ?", key, trial)
            try remove([trial], in: db)
        }
    }
}
