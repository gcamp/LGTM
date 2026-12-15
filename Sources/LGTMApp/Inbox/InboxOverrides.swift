import Foundation

/// Read and done marks the user made here, applied over polls until GitHub agrees or the thread moves again.
struct InboxOverrides: Equatable {
    var read: [InboxItem.ID: Date] = [:]    // thread id → its updatedAt when marked
    var done: [InboxItem.ID: Date] = [:]

    /// `items` with these marks, plus threads of `previous` in `held` that GitHub no longer lists, so the one the user
    /// is on doesn't vanish; marking it done here still removes it.
    func apply(to items: [InboxItem], holding held: Set<InboxItem.ID>, previous: [InboxItem]) -> [InboxItem] {
        var result = apply(to: items)
        let listed = Set(items.map(\.id))
        for var item in previous where held.contains(item.id) && !listed.contains(item.id) && done[item.id] == nil {
            item.doneOnGitHub = true
            item.unread = false
            let index = result.firstIndex { $0.updatedAt < item.updatedAt } ?? result.endIndex
            result.insert(item, at: index)
        }
        return result
    }

    func apply(to items: [InboxItem]) -> [InboxItem] {
        items.compactMap { item in
            if let doneAt = done[item.id], item.updatedAt <= doneAt || !item.unread { return nil }
            var item = item
            if let readAt = read[item.id], item.updatedAt <= readAt { item.unread = false }
            return item
        }
    }

    /// Forgets marks on threads GitHub no longer lists, and done marks on threads someone else's activity made unread.
    /// The user's own review or comment moves a thread but leaves it read, so it stays done.
    mutating func prune(keeping items: [InboxItem]) {
        let ids = Set(items.map(\.id))
        let reopened = Set(items.filter { item in done[item.id].map { item.unread && item.updatedAt > $0 } ?? false }.map(\.id))
        read = read.filter { ids.contains($0.key) }
        done = done.filter { ids.contains($0.key) && !reopened.contains($0.key) }
    }

    /// Threads to announce: new since the previous poll, or updated since then.
    static func newThreads(in items: [InboxItem], previous: [InboxItem.ID: Date]) -> [InboxItem] {
        items.filter { item in
            guard item.unread else { return false }
            guard let seen = previous[item.id] else { return true }
            return item.updatedAt > seen
        }
    }
}

/// Threads marked done in LGTM, the `inbox_done` table: GitHub's API keeps listing them, so LGTM has to remember.
enum InboxDoneMarks {
    static func load(in db: Database = .shared) -> [InboxItem.ID: Date] {
        var done: [InboxItem.ID: Date] = [:]
        for row in (try? db.query("SELECT thread_id, updated_at FROM inbox_done")) ?? [] {
            guard let id = row.string("thread_id"), let updatedAt = row.date("updated_at") else { continue }
            done[id] = updatedAt
        }
        return done
    }

    static func save(_ done: [InboxItem.ID: Date], in db: Database = .shared) {
        do {
            try db.transaction {
                try db.execute("DELETE FROM inbox_done")
                for (id, updatedAt) in done {
                    try db.execute("INSERT INTO inbox_done (thread_id, updated_at) VALUES (?, ?)", id, updatedAt)
                }
            }
        } catch {
            NSLog("LGTM: couldn't save the inbox done marks: \(error)")
        }
    }
}
