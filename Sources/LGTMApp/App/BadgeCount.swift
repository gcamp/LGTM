import Foundation

/// The notifications the Dock badge and the menu bar count.
enum BadgeInbox: String, CaseIterable {
    case unread, all, nothing

    var label: String {
        switch self {
        case .unread: "Unread"
        case .all: "All"
        case .nothing: "Nothing"
        }
    }
}

/// The sidebar rows the Dock badge and the menu bar count, by the filter preset that shows them.
enum BadgeRows: String, CaseIterable {
    case needsMe, needsMeNow, nothing

    var label: String {
        switch self {
        case .needsMe: "Needs Me"
        case .needsMeNow: "Needs Me Now"
        case .nothing: "Nothing"
        }
    }

    var statuses: Set<SidebarStatus> {
        switch self {
        case .needsMe: SidebarStatus.needsMe
        case .needsMeNow: SidebarStatus.needsMeNow
        case .nothing: []
        }
    }
}

extension ReviewHub {
    /// The number on the Dock icon and in the menu bar: each row once, though it also has notifications. Snoozed ones never count.
    func badgeCount(inbox: BadgeInbox, rows: BadgeRows) -> Int {
        let sidebar = store.sidebar
        let items = sidebar.groups.flatMap(\.items) + sidebar.loose
        var counted = Set(items.filter { !badgeStatuses($0).isDisjoint(with: rows.statuses) }.map(\.target))
        guard inbox != .nothing else { return counted.count }
        counted.formUnion(store.inboxFolding.unreadRows.filter { !store.isSnoozed($0) })
        // Read threads on a PR's row don't show there, so only the Inbox section's count.
        return counted.count + store.inboxList.count { $0.unread || (inbox == .all && !$0.doneOnGitHub) }
    }

    /// Tips only refresh with the window open, so an unread reply also ends the wait on Claude.
    private func badgeStatuses(_ item: ProjectItem) -> Set<SidebarStatus> {
        let review = status(for: item.target)
        return SidebarStatus.of(
            item, review: review == .waiting && store.hasUnreadReplies(item.target) ? .replied : review, quickActionRunning: false,
            snoozed: store.isSnoozed(item.target))
    }
}
