import Foundation

/// A sidebar group's items split into those the user can act on and those waiting on a reviewer or Claude,
/// or snoozed, which collapse into a tail at the end of the group.
struct SidebarTail: Equatable {
    var actionable: [ProjectItem] = []
    var waiting: [ProjectItem] = []
    /// The rows above the tail: the actionable ones, and those waiting whose group has one, since it ships as one.
    var top: [ProjectItem] = []

    /// Nothing for the user to do: a reviewer or Claude has the next move. A draft only counts with one of the others.
    static let waitingStatuses: Set<SidebarStatus> = [
        .handled, .awaitingReview, .waitingOnClaude, .quickActionRunning, .draft, .snoozed,
    ]

    static func isWaiting(_ statuses: Set<SidebarStatus>) -> Bool {
        !statuses.subtracting([.draft]).isEmpty && statuses.isSubset(of: waitingStatuses)
    }

    /// `needsUser` overrides the statuses, e.g. Claude replied or got stuck, except a snooze: activity doesn't wake it.
    /// A filter shows its matches flat, with no tail.
    init(
        _ items: [ProjectItem], statuses: [ReviewTarget: Set<SidebarStatus>], needsUser: Set<ReviewTarget>, filtering: Bool,
        reviewGroups: [ReviewGroup] = [], snoozedOnGroup: Set<ReviewTarget> = []
    ) {
        guard !filtering else {
            actionable = items
            top = items
            return
        }
        for item in items {
            if Self.isFolded(statuses[item.target] ?? [], needsUser: needsUser.contains(item.target)) {
                waiting.append(item)
            } else {
                actionable.append(item)
            }
        }
        // One snoozed for another reason stays folded, whatever its group does.
        let companions = ReviewGroup.companions(
            of: actionable.map(\.member.key),
            among: waiting.filter { statuses[$0.target]?.contains(.snoozed) != true || snoozedOnGroup.contains($0.target) }
                .map(\.member.key),
            groups: reviewGroups)
        waiting.removeAll { companions.contains($0.member.key) }
        let folded = Set(waiting.map(\.target))
        top = items.filter { !folded.contains($0.target) }
    }

    /// Whether an item with `statuses` goes in the tail when nothing filters the group.
    static func isFolded(_ statuses: Set<SidebarStatus>, needsUser: Bool) -> Bool {
        statuses.contains(.snoozed) || (!needsUser && isWaiting(statuses))
    }

    /// Every waiting item when expanded; collapsed, only the selected ones, so the selection never disappears.
    func shownWaiting(expanded: Bool, selection: Set<SidebarSelection>) -> [ProjectItem] {
        expanded ? waiting : waiting.filter { selection.contains(.review($0.target)) }
    }

    func hiddenCount(expanded: Bool, selection: Set<SidebarSelection>) -> Int {
        waiting.count - shownWaiting(expanded: expanded, selection: selection).count
    }
}
