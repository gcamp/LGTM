import Foundation

/// The sidebar's top-level sections, which the user can each collapse.
enum SidebarSectionKey: String, CaseIterable {
    case inbox, suggestions, projects, prs

    var title: String {
        switch self {
        case .inbox: "Inbox"
        case .suggestions: "Suggested Projects"
        case .projects: "Projects"
        case .prs: "PRs"
        }
    }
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
        var reviewGroups: [ReviewGroup] = []
        var collapsedGroups: Set<ReviewGroup.ID> = []

        /// Its rows above the tail, and the tail's that show.
        func rows(selection: Set<SidebarSelection>) -> (top: [ReviewListRow<ProjectItem>], waiting: [ReviewListRow<ProjectItem>]) {
            let lists = [tail.top, tail.shownWaiting(expanded: isTailExpanded, selection: selection)]
            let rows = ReviewGroup.rows(lists, groups: reviewGroups) { $0.member.key }
            return (rows[0], rows[1])
        }

        /// Its review rows top to bottom: none while collapsed, the waiting ones after the actionable ones.
        func shownItems(selection: Set<SidebarSelection>) -> [ProjectItem] {
            guard !isCollapsed else { return [] }
            let rows = rows(selection: selection)
            return (rows.top + rows.waiting).flatMap { row -> [ProjectItem] in
                switch row {
                case .item(let item): [item]
                case .group(let group, let items): collapsedGroups.contains(group.id) ? [] : items
                }
            }
        }
    }

    /// The "PRs" section's key among project ids, for the expanded tails.
    static let looseKey = "prs"

    /// The items the filter leaves, for the suggestions and the empty state.
    var shown = SidebarGrouping()
    var groups: [Section] = []
    /// The snoozed projects folded below the others.
    var snoozed: [Section] = []
    var showsSnoozed = false
    var loose: Section?

    /// `notified` rows have an unread GitHub notification, which neither the filter nor the waiting tail hides.
    init(
        _ sidebar: SidebarGrouping, statuses: [ReviewTarget: Set<SidebarStatus>], needsUser: Set<ReviewTarget>,
        filter: SidebarFilter, selection: Set<SidebarSelection>, collapsed: Set<ProjectID>, expandedTails: Set<String>,
        collapsedSections: Set<SidebarSectionKey> = [], collapsedGroups: Set<ReviewGroup.ID> = [],
        snoozedOnGroup: Set<ReviewTarget> = [], notified: Set<ReviewTarget> = [], done: Set<ProjectID> = [],
        snoozedProjects: Set<ProjectID> = [], showsSnoozedProjects: Bool = false, isSearching: Bool = false
    ) {
        var sidebar = sidebar
        for index in sidebar.groups.indices { sidebar.groups[index].isDone = done.contains(sidebar.groups[index].id) }
        shown = filter.apply(to: sidebar, statuses: statuses, keeping: selection, notified: notified)
        let needsUser = needsUser.union(notified)
        for group in shown.groups {
            let tail = SidebarTail(
                group.items, statuses: statuses, needsUser: needsUser, filter: filter,
                reviewGroups: group.reviewGroups, snoozedOnGroup: snoozedOnGroup)
            groups.append(Section(
                id: group.id, group: group, tail: tail,
                isCollapsed: collapsedSections.contains(.projects) || collapsed.contains(group.id),
                isTailExpanded: expandedTails.contains(group.id), reviewGroups: group.reviewGroups, collapsedGroups: collapsedGroups))
        }
        let fold = ProjectFold(groups, filter: filter, isSearching: isSearching) { snoozedProjects.contains($0.id) }
        (groups, snoozed, showsSnoozed) = (fold.listed, fold.snoozed, showsSnoozedProjects)
        if !shown.loose.isEmpty {
            let tail = SidebarTail(
                shown.loose, statuses: statuses, needsUser: needsUser, filter: filter,
                reviewGroups: shown.looseReviewGroups, snoozedOnGroup: snoozedOnGroup)
            loose = Section(
                id: Self.looseKey, tail: tail, isCollapsed: collapsedSections.contains(.prs),
                isTailExpanded: expandedTails.contains(Self.looseKey), reviewGroups: shown.looseReviewGroups,
                collapsedGroups: collapsedGroups)
        }
    }

    /// Every snoozed project when expanded; collapsed, only those with something selected, so the selection never disappears.
    func shownSnoozed(selection: Set<SidebarSelection>) -> [Section] {
        showsSnoozed ? snoozed : snoozed.filter { section in
            selection.contains(.project(section.id))
                || section.group?.items.contains { selection.contains(.review($0.target)) } == true
        }
    }

    /// Every review row in display order, which ⌥⌘↓ and ⌥⌘↑ step through.
    func reviewOrder(selection: Set<SidebarSelection>) -> [ReviewTarget] {
        (groups + shownSnoozed(selection: selection) + (loose.map { [$0] } ?? [])).flatMap { $0.shownItems(selection: selection) }.map(\.target)
    }
}
