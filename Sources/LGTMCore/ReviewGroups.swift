import Foundation

public enum ReviewGroupRecordError: Error, CustomStringConvertible, Equatable {
    case tooFew
    case acrossProjects([String])
    case taken(String, by: String)
    case notFound(String)

    public var description: String {
        switch self {
        case .tooFew: "A group needs at least two reviews."
        case .acrossProjects(let homes):
            "A group stays inside one project, or outside all of them, and these are in \(homes.joined(separator: ", ")). "
                + "Pass --project <id> to move them all into one."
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

    public static func create(_ group: ReviewGroup, in db: Database = .shared) throws {
        try db.execute("INSERT INTO review_groups (id, name) VALUES (?, ?)", group.id.uuidString, group.name)
        try add(group.members, to: group.id, in: db)
    }

    /// A new group of trials and PRs for a session or script. With `project`, those outside it move there first.
    public static func form(
        name: String, trials: [TrialID], pullRequests: [String], movingTo project: ProjectID? = nil, in db: Database = .shared
    ) throws -> ReviewGroup {
        let keys = try pullRequests.map { text in
            guard let key = PullRequestRef.parse(text)?.key else { throw ProjectError.invalidPullRequest(text) }
            return key
        }
        let group = try db.transaction {
            var seen: Set<String> = []
            let members = (trials + keys).filter { seen.insert($0).inserted }
            guard members.count > 1 else { throw ReviewGroupRecordError.tooFew }
            for group in try all(in: db) {
                if let member = members.first(where: group.members.contains) { throw ReviewGroupRecordError.taken(member, by: group.name) }
            }
            let projects = try ProjectRecords.all(in: db)
            let homes = try trials.map { id in
                guard let trial = try TrialRecords.record(id, in: db) else { throw TrialError.notFound(id) }
                return projects.holding(trial)?.id
            }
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
                // A PR no project lists may still be in one through its session, which only the app knows.
                let known = homes + keys.compactMap { key in projects.first { $0.pullRequests.contains(key) }?.id }
                guard Set(known).count < 2 else {
                    throw ReviewGroupRecordError.acrossProjects(Set(known.map { $0 ?? "no project" }).sorted())
                }
            }
            let group = ReviewGroup(name: name, members: members)
            try create(group, in: db)
            return group
        }
        db.notifyChanged()
        return group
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
