import Foundation

/// The Inbox section's rows: unread threads and the selected ones on top, then the read ones behind the footer's toggle.
struct InboxRows {
    static let showsReadKey = "showsReadInbox"

    var shown: [InboxItem] = []
    var read: [InboxItem] = []

    init(_ items: [InboxItem], selected: Set<InboxItem.ID>) {
        for item in items {
            if item.unread || selected.contains(item.id) { shown.append(item) } else { read.append(item) }
        }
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
