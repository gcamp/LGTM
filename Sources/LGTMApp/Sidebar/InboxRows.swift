import Foundation

/// The Inbox section's rows: threads Claude is working on, then unread and selected ones, then the read ones behind the
/// footer's toggle.
struct InboxRows {
    static let showsReadKey = "showsReadInbox"

    var shown: [InboxItem] = []
    var read: [InboxItem] = []

    init(_ items: [InboxItem], selected: Set<InboxItem.ID>, active: Set<InboxItem.ID> = []) {
        var working: [InboxItem] = []
        for item in items {
            if active.contains(item.id) {
                working.append(item)
            } else if item.unread || selected.contains(item.id) {
                shown.append(item)
            } else {
                read.append(item)
            }
        }
        shown = working + shown
    }

    func order(showsRead: Bool) -> [InboxItem.ID] {
        (shown + (showsRead ? read : [])).map(\.id)
    }

    /// The row that takes the selection once `removed` leave: the first one still listed below them, else above.
    static func successor(of removed: Set<InboxItem.ID>, in order: [InboxItem.ID], listed: Set<InboxItem.ID>) -> InboxItem.ID? {
        guard let start = order.firstIndex(where: removed.contains) else { return nil }
        let remaining = order.indices.filter { listed.contains(order[$0]) && !removed.contains(order[$0]) }
        return (remaining.first { $0 > start } ?? remaining.last).map { order[$0] }
    }
}
