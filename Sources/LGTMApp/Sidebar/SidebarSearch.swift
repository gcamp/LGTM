import Foundation

extension SidebarSearch {
    func apply(to sidebar: SidebarGrouping, reviewGroups: [ReviewGroup] = []) -> SidebarGrouping {
        guard isActive else { return sidebar }
        let members = Set(reviewGroups.filter { matches([$0.name]) }.flatMap(\.members))
        func includes(_ item: ProjectItem) -> Bool { members.contains(item.member.key) || matches(item) }
        let groups = sidebar.groups.compactMap { group -> ProjectGroup? in
            if matches([group.project.name]) { return group }
            var kept = group
            kept.items = group.items.filter(includes)
            return kept.items.isEmpty ? nil : kept
        }
        return SidebarGrouping(groups: groups, loose: sidebar.loose.filter(includes))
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
