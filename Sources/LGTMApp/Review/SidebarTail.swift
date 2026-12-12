import Foundation

/// A sidebar group's items split into those the user can act on and those waiting on a reviewer or Claude,
/// or snoozed, which collapse into a tail at the end of the group.
struct SidebarTail: Equatable {
    var actionable: [ProjectItem] = []
    var waiting: [ProjectItem] = []

    /// Nothing for the user to do: a reviewer or Claude has the next move. A draft only counts with one of the others.
    static let waitingStatuses: Set<SidebarStatus> = [
        .handled, .awaitingReview, .waitingOnClaude, .quickActionRunning, .draft, .snoozed,
    ]

    static func isWaiting(_ statuses: Set<SidebarStatus>) -> Bool {
        !statuses.subtracting([.draft]).isEmpty && statuses.isSubset(of: waitingStatuses)
    }

    /// `needsUser` overrides the statuses, e.g. Claude replied or got stuck, except a snooze: activity doesn't wake it.
    /// A filter shows its matches flat, with no tail.
    init(_ items: [ProjectItem], statuses: [ReviewTarget: Set<SidebarStatus>], needsUser: Set<ReviewTarget>, filtering: Bool) {
        guard !filtering else {
            actionable = items
            return
        }
        for item in items {
            let itemStatuses = statuses[item.target] ?? []
            if itemStatuses.contains(.snoozed) || (!needsUser.contains(item.target) && Self.isWaiting(itemStatuses)) {
                waiting.append(item)
            } else {
                actionable.append(item)
            }
        }
    }

    /// Every waiting item when expanded; collapsed, only the selected ones, so the selection never disappears.
    func shownWaiting(expanded: Bool, selection: Set<SidebarSelection>) -> [ProjectItem] {
        expanded ? waiting : waiting.filter { selection.contains(.review($0.target)) }
    }

    func hiddenCount(expanded: Bool, selection: Set<SidebarSelection>) -> Int {
        waiting.count - shownWaiting(expanded: expanded, selection: selection).count
    }
}
