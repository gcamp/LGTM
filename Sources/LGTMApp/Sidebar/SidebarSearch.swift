import Foundation

extension SidebarSearch {
    func apply(to sidebar: SidebarGrouping) -> SidebarGrouping {
        guard isActive else { return sidebar }
        let groups = sidebar.groups.compactMap { group -> ProjectGroup? in
            if matches([group.project.name]) { return group }
            var kept = group
            kept.items = group.items.filter(matches)
            return kept.items.isEmpty ? nil : kept
        }
        return SidebarGrouping(groups: groups, loose: sidebar.loose.filter(matches))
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
