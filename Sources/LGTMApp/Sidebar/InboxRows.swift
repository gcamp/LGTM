import Foundation
import LGTMSync

typealias InboxRows = InboxThreadRows<InboxItem>

extension InboxThreadRows<InboxItem> {
    static var showsReadKey: String { "showsReadInbox" }

    /// The `selected` ones show as unread ones do, so opening one doesn't move it.
    init(_ items: [InboxItem], selected: Set<InboxItem.ID>, active: Set<InboxItem.ID> = []) {
        self.init(items, isActive: { active.contains($0.id) }, isUnread: { $0.unread || selected.contains($0.id) })
    }

    /// The row that takes the selection once `removed` leave: the first one still listed below them, else above.
    static func successor(of removed: Set<InboxItem.ID>, in order: [InboxItem.ID], listed: Set<InboxItem.ID>) -> InboxItem.ID? {
        guard let start = order.firstIndex(where: removed.contains) else { return nil }
        let remaining = order.indices.filter { listed.contains(order[$0]) && !removed.contains(order[$0]) }
        return (remaining.first { $0 > start } ?? remaining.last).map { order[$0] }
    }
}
