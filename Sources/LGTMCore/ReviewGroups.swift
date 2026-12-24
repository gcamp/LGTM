import Foundation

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
