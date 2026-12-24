import Foundation

public enum ReviewGroups {
    public static func all(in db: Database = .shared) throws -> [ReviewGroup] {
        let rows = try db.query("""
            SELECT g.id, g.name, g.project_id, m.member FROM review_groups g
            JOIN review_group_members m ON g.id = m.group_id ORDER BY g.rowid, m.rowid
            """)
        var result: [ReviewGroup] = []
        for row in rows {
            guard let id = UUID(uuidString: row.string("id") ?? ""), let name = row.string("name"),
                  let member = row.string("member") else { continue }
            if result.last?.id != id { result.append(ReviewGroup(id: id, projectID: row.string("project_id"), name: name, members: [])) }
            result[result.count - 1].members.append(member)
        }
        return result
    }

    /// Compare the entire snapshot so a stale editor or queued phone action can't undo a publish or another edit.
    public static func replace(_ old: ReviewGroup?, with new: ReviewGroup?, in db: Database = .shared) throws -> Bool {
        let changed = try db.transaction {
            if let old {
                guard try all(in: db).contains(old), new == nil || new?.id == old.id else { return false }
            }
            if let new {
                guard !new.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      new.members.count >= (old == nil ? 2 : 1), Set(new.members).count == new.members.count else { return false }
            }
            if let old { try db.execute("DELETE FROM review_groups WHERE id = ?", old.id.uuidString) }
            if let new {
                try db.execute("INSERT INTO review_groups VALUES (?, ?, ?)", new.id.uuidString, new.name, new.projectID)
                for member in new.members {
                    try db.execute("INSERT INTO review_group_members VALUES (?, ?)", member, new.id.uuidString)
                }
            }
            return true
        }
        if changed { db.notifyChanged() }
        return changed
    }

    /// Moving a whole group preserves it. A partial move detaches just the departing reviews.
    public static func move(_ keys: Set<String>, to target: ProjectID?, from source: ProjectID? = nil, in db: Database) throws {
        guard !keys.isEmpty else { return }
        try db.transaction {
            for group in try all(in: db) where group.projectID != target && (source == nil || group.projectID == source) {
                let moved = keys.intersection(group.members)
                if moved.count == group.members.count {
                    try db.execute("UPDATE review_groups SET project_id = ? WHERE id = ?", target, group.id.uuidString)
                } else {
                    for key in moved { try db.execute("DELETE FROM review_group_members WHERE member = ?", key) }
                }
            }
        }
    }

    public static func published(_ trial: TrialID, as key: String, in db: Database = .shared) throws {
        try db.execute("UPDATE OR IGNORE review_group_members SET member = ? WHERE member = ?", key, trial)
        db.notifyChanged()
    }
}
