import Foundation

extension SidebarSearch {
    func apply(to sidebar: SidebarGrouping) -> SidebarGrouping {
        guard isActive else { return sidebar }
        let groups = sidebar.groups.compactMap { group -> ProjectGroup? in
            guard let items = items(group.items, project: group.project.name, groups: group.reviewGroups) else { return nil }
            var kept = group
            kept.items = items
            return kept
        }
        return SidebarGrouping(
            groups: groups, loose: items(sidebar.loose, project: nil, groups: sidebar.looseReviewGroups) ?? [],
            looseReviewGroups: sidebar.looseReviewGroups)
    }

    private func items(_ items: [ProjectItem], project: String?, groups: [ReviewGroup]) -> [ProjectItem]? {
        rows(items, project: project, groups: groups, key: \.member.key, fields: \.searchFields)
    }

    func matches(_ item: ProjectItem) -> Bool { matches(item.searchFields) }
    func matches(_ item: InboxItem) -> Bool { matches(item.searchFields) }
}

extension ProjectItem {
    var searchFields: [String] {
        var fields = [title, branch, reference ?? ""]
        if case .trial(let trial) = self { fields.append(URL(fileURLWithPath: trial.repoPath).lastPathComponent) }
        return fields
    }
}

extension InboxItem {
    var searchFields: [String] { [title, repo] + (number.map { ["#\($0)"] } ?? []) }
}
