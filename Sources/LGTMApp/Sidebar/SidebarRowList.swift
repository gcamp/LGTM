import Foundation

/// One row of the sidebar's table. A row keeps its `id` wherever it goes, so a review that wakes, joins a group or changes
/// project moves instead of being removed and added.
struct SidebarRow: Equatable, Identifiable {
    enum ID: Hashable {
        case section(SidebarSectionKey), inbox(InboxItem.ID), inboxFooter, inboxZero, suggestion(String), project(ProjectID)
        case group(ReviewGroup.ID), review(ReviewTarget), waitingToggle(String), snoozedProjects
    }

    enum Content: Equatable {
        case section(SidebarSectionKey, count: Int, badge: Int, badgeHelp: String)
        case inbox(InboxItem)
        case inboxFooter(readCount: Int, total: Int)
        case inboxZero
        case suggestion(ProjectSuggestion, titles: [String])
        case project(ProjectGroup, SidebarTail)
        case group(ReviewGroup)
        case review(ProjectItem)
        /// `section` is the project's id or `SidebarLayout.looseKey`.
        case waitingToggle(section: String, count: Int)
        case snoozedProjects(count: Int)
    }

    var content: Content
    /// How far under projects and groups it sits: 0 for the headers, the inbox and the PRs in no project.
    var level = 0
    var isInProject = false
    /// Nil for a row that doesn't fold, or that a search holds open.
    var isExpanded: Bool?

    var id: ID {
        switch content {
        case .section(let key, _, _, _): .section(key)
        case .inbox(let item): .inbox(item.id)
        case .inboxFooter: .inboxFooter
        case .inboxZero: .inboxZero
        case .suggestion(let suggestion, _): .suggestion(suggestion.id)
        case .project(let group, _): .project(group.id)
        case .group(let group): .group(group.id)
        case .review(let item): .review(item.target)
        case .waitingToggle(let section, _): .waitingToggle(section)
        case .snoozedProjects: .snoozedProjects
        }
    }

    /// What selecting it selects; nil for headers and buttons, which can't be.
    var selection: SidebarSelection? {
        switch id {
        case .inbox(let id): .inbox(id)
        case .project(let id): .project(id)
        case .group(let id): .group(id)
        case .review(let target): .review(target)
        case .section, .inboxFooter, .inboxZero, .suggestion, .waitingToggle, .snoozedProjects: nil
        }
    }

    /// About how tall it is, for while it is out of view and not measured yet.
    var guessedHeight: CGFloat {
        switch content {
        case .section: 38
        case .project: 32
        case .group: 46
        case .review: 78.5
        case .inbox: 62
        case .suggestion: 120
        case .waitingToggle, .snoozedProjects, .inboxFooter, .inboxZero: 37
        }
    }

    /// A project or group, which draws a chevron and folds with the arrow keys.
    var isFolder: Bool {
        switch content {
        case .project, .group: true
        default: false
        }
    }
}

extension SidebarLayout {
    /// Every row below the inbox and the suggestions. A search holds every project and group open.
    func rows(
        selection: Set<SidebarSelection>, collapsedSections: Set<SidebarSectionKey>, isSearching: Bool, notified: Set<ReviewTarget>
    ) -> [SidebarRow] {
        func badge(_ items: [ProjectItem], if collapsed: Bool) -> Int {
            collapsed ? items.count { notified.contains($0.target) } : 0
        }
        func header(_ key: SidebarSectionKey, count: Int, badge: Int, isCollapsed: Bool) -> SidebarRow {
            SidebarRow(
                content: .section(key, count: count, badge: badge, badgeHelp: "PRs with unread notifications"), isExpanded: !isCollapsed)
        }
        var rows: [SidebarRow] = []
        if !groups.isEmpty || !snoozed.isEmpty {
            let isCollapsed = collapsedSections.contains(.projects)
            rows.append(header(
                .projects, count: groups.count, badge: badge(groups.flatMap { $0.group?.items ?? [] }, if: isCollapsed), isCollapsed: isCollapsed))
            func listed(_ sections: [Section]) -> [SidebarRow] {
                sections.flatMap { section -> [SidebarRow] in
                    guard let group = section.group else { return [] }
                    let header = SidebarRow(content: .project(group, section.tail), isExpanded: isSearching ? nil : !section.isCollapsed)
                    return [header] + (section.isCollapsed ? [] : section.listRows(selection: selection, isSearching: isSearching))
                }
            }
            if !isCollapsed {
                let kept = shownSnoozed(selection: selection)
                let count = showsSnoozed ? snoozed.count : snoozed.count - kept.count
                rows += listed(groups)
                if count > 0 { rows.append(SidebarRow(content: .snoozedProjects(count: count), isExpanded: showsSnoozed)) }
                rows += listed(kept)
            }
        }
        if let loose {
            rows.append(header(
                .prs, count: loose.tail.actionable.count, badge: badge(shown.loose, if: loose.isCollapsed), isCollapsed: loose.isCollapsed))
            if !loose.isCollapsed { rows += loose.listRows(selection: selection, isSearching: isSearching) }
        }
        return rows
    }
}

extension SidebarLayout.Section {
    /// Everything under its header: the reviews the user can act on, the waiting toggle when it shows, then the waiting ones.
    func listRows(selection: Set<SidebarSelection>, isSearching: Bool) -> [SidebarRow] {
        let isInProject = group != nil, level = isInProject ? 1 : 0
        func row(_ content: SidebarRow.Content, level: Int, isExpanded: Bool? = nil) -> SidebarRow {
            SidebarRow(content: content, level: level, isInProject: isInProject, isExpanded: isExpanded)
        }
        func listed(_ rows: [ReviewListRow<ProjectItem>]) -> [SidebarRow] {
            rows.flatMap { listed -> [SidebarRow] in
                switch listed {
                case .item(let item): return [row(.review(item), level: level)]
                case .group(let group, let items):
                    let isExpanded = !collapsedGroups.contains(group.id)
                    let header = row(.group(group), level: level, isExpanded: isSearching ? nil : isExpanded)
                    return [header] + (isExpanded ? items.map { row(.review($0), level: level + 1) } : [])
                }
            }
        }
        let (top, waiting) = rows(selection: selection)
        let count = isTailExpanded ? tail.waiting.count : tail.hiddenCount(expanded: false, selection: selection)
        let toggle = row(.waitingToggle(section: id, count: count), level: level, isExpanded: isTailExpanded)
        return listed(top) + (count > 0 ? [toggle] : []) + listed(waiting)
    }
}

/// What takes a table from one list of rows to the next, each step's indexes counting the steps before it, as
/// `NSTableView` takes them between `beginUpdates` and `endUpdates`.
enum RowChange: Equatable {
    case remove(at: Int), insert(at: Int), move(from: Int, to: Int)

    /// Both lists hold each id once. Rows that keep their order aren't touched: only the ones between them move.
    static func changes<ID: Hashable>(from old: [ID], to new: [ID]) -> [RowChange] {
        let listed = Set(new), known = Set(old)
        var current = old
        var changes: [RowChange] = []
        for index in old.indices.reversed() where !listed.contains(old[index]) {
            current.remove(at: index)
            changes.append(.remove(at: index))
        }
        let settled = new.filter(known.contains)
        let moved = Set(settled.difference(from: current).compactMap { change -> ID? in
            if case .insert(_, let id, _) = change { id } else { nil }
        })
        for (index, id) in new.enumerated() where !known.contains(id) || moved.contains(id) {
            // Behind the row it follows, which is in place by now; rows still to move may sit in between.
            let after = index == 0 ? 0 : current.firstIndex(of: new[index - 1])! + 1
            if let from = current.firstIndex(of: id) {
                let to = from < after ? after - 1 : after
                guard from != to else { continue }
                current.remove(at: from)
                current.insert(id, at: to)
                changes.append(.move(from: from, to: to))
            } else {
                current.insert(id, at: after)
                changes.append(.insert(at: after))
            }
        }
        return changes
    }
}
