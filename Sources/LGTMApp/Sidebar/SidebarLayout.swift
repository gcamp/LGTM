import Foundation

/// The sidebar's top-level sections, which the user can each collapse.
enum SidebarSectionKey: String, CaseIterable {
    case inbox, suggestions, projects, prs
}

extension SidebarGrouping {
    /// The section `selection`'s row is in.
    func section(holding selection: SidebarSelection) -> SidebarSectionKey {
        switch selection {
        case .inbox: .inbox
        case .project: .projects
        case .group(let id): looseReviewGroups.contains { $0.id == id } ? .prs : .projects
        case .review(let target): loose.contains { $0.target == target } ? .prs : .projects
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

        /// Everything under its header, top to bottom, the waiting toggle included when it shows.
        func listRows(selection: Set<SidebarSelection>) -> [Row] {
            let (top, waiting) = rows(selection: selection)
            let hidden = tail.hiddenCount(expanded: isTailExpanded, selection: selection)
            let count = isTailExpanded ? tail.waiting.count : hidden
            return top.map(Row.review) + (count > 0 ? [.waitingToggle(count: count)] : []) + waiting.map(Row.review)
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

    /// A row under a section's header. A review keeps its identity on either side of the waiting toggle.
    enum Row: Identifiable {
        case review(ReviewListRow<ProjectItem>)
        case waitingToggle(count: Int)

        enum ID: Hashable {
            case review(ReviewListRow<ProjectItem>.ID)
            case waitingToggle
        }

        var id: ID {
            switch self {
            case .review(let row): .review(row.id)
            case .waitingToggle: .waitingToggle
            }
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
        collapsedSections: Set<SidebarSectionKey> = [], collapsedGroups: Set<ReviewGroup.ID> = [],
        snoozedOnGroup: Set<ReviewTarget> = [], notified: Set<ReviewTarget> = []
    ) {
        shown = filter.apply(to: sidebar, statuses: statuses, keeping: selection, notified: notified)
        let needsUser = needsUser.union(notified)
        for group in shown.groups {
            let tail = SidebarTail(
                group.items, statuses: statuses, needsUser: needsUser, filtering: filter.revealsWaiting,
                reviewGroups: group.reviewGroups, snoozedOnGroup: snoozedOnGroup)
            groups.append(Section(
                id: group.id, group: group, tail: tail,
                isCollapsed: collapsedSections.contains(.projects) || collapsed.contains(group.id),
                isTailExpanded: expandedTails.contains(group.id), reviewGroups: group.reviewGroups, collapsedGroups: collapsedGroups))
        }
        if !shown.loose.isEmpty {
            let tail = SidebarTail(
                shown.loose, statuses: statuses, needsUser: needsUser, filtering: filter.revealsWaiting,
                reviewGroups: shown.looseReviewGroups, snoozedOnGroup: snoozedOnGroup)
            loose = Section(
                id: Self.looseKey, tail: tail, isCollapsed: collapsedSections.contains(.prs),
                isTailExpanded: expandedTails.contains(Self.looseKey), reviewGroups: shown.looseReviewGroups,
                collapsedGroups: collapsedGroups)
        }
    }

    /// Every review row in display order, which ⌥⌘↓ and ⌥⌘↑ step through.
    func reviewOrder(selection: Set<SidebarSelection>) -> [ReviewTarget] {
        (groups + (loose.map { [$0] } ?? [])).flatMap { $0.shownItems(selection: selection) }.map(\.target)
    }
}
