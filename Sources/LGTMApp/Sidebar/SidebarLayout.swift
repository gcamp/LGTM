import Foundation

/// The sidebar's top-level sections, which the user can each collapse.
enum SidebarSectionKey: String, CaseIterable {
    case inbox, suggestions, projects, prs
}

/// The sidebar below the inbox as it is shown: filtered, split into tails, with each disclosure's state.
/// The rows and Next/Previous Review both read it, so keyboard navigation walks exactly the visible rows.
struct SidebarLayout: Equatable {
    /// A project, or the PRs in none, with the expansion state its rows are drawn with.
    struct Section: Equatable, Identifiable {
        var id: String
        var group: ProjectGroup?
        var tail: SidebarTail
        var isCollapsed = false
        var isTailExpanded = false

        /// Its review rows top to bottom: none while collapsed, the waiting ones after the actionable ones.
        func shownItems(selection: Set<SidebarSelection>) -> [ProjectItem] {
            guard !isCollapsed else { return [] }
            return tail.actionable + tail.shownWaiting(expanded: isTailExpanded, selection: selection)
        }
    }

    /// The "PRs" section's key among project ids, for the expanded tails.
    static let looseKey = "prs"

    /// The items the filter leaves, for the suggestions and the empty state.
    var shown = SidebarGrouping()
    var groups: [Section] = []
    var loose: Section?

    /// `notified` rows have an unread GitHub notification, which neither the filter nor the waiting tail hides.
    init(
        _ sidebar: SidebarGrouping, statuses: [ReviewTarget: Set<SidebarStatus>], needsUser: Set<ReviewTarget>,
        filter: SidebarFilter, selection: Set<SidebarSelection>, collapsed: Set<ProjectID>, expandedTails: Set<String>,
        collapsedSections: Set<SidebarSectionKey> = [], notified: Set<ReviewTarget> = [], reviewGroups: [ReviewGroup] = []
    ) {
        shown = filter.apply(to: sidebar, statuses: statuses, keeping: selection, notified: notified)
        let needsUser = needsUser.union(notified)
        func together(_ items: [ProjectItem]) -> [ProjectItem] {
            ReviewGroup.ordered(items, groups: reviewGroups) { $0.member.key }
        }
        for group in shown.groups {
            let tail = SidebarTail(together(group.items), statuses: statuses, needsUser: needsUser, filtering: filter.revealsWaiting)
            groups.append(Section(
                id: group.id, group: group, tail: tail,
                isCollapsed: collapsedSections.contains(.projects) || collapsed.contains(group.id),
                isTailExpanded: expandedTails.contains(group.id)))
        }
        if !shown.loose.isEmpty {
            let tail = SidebarTail(together(shown.loose), statuses: statuses, needsUser: needsUser, filtering: filter.revealsWaiting)
            loose = Section(
                id: Self.looseKey, tail: tail, isCollapsed: collapsedSections.contains(.prs),
                isTailExpanded: expandedTails.contains(Self.looseKey))
        }
    }

    /// Every review row in display order, which ⌥⌘↓ and ⌥⌘↑ step through.
    func reviewOrder(selection: Set<SidebarSelection>) -> [ReviewTarget] {
        (groups + (loose.map { [$0] } ?? [])).flatMap { $0.shownItems(selection: selection) }.map(\.target)
    }
}
