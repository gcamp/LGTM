import Foundation

extension SidebarSearch {
    func apply(to sidebar: SidebarGrouping) -> SidebarGrouping {
        guard isActive else { return sidebar }
        let groups = sidebar.groups.compactMap { group -> ProjectGroup? in
            if matches([group.project.name]) { return group }
            var kept = group
            kept.items = self.items(group.items, groups: group.reviewGroups)
            return kept.items.isEmpty ? nil : kept
        }
        return SidebarGrouping(
            groups: groups, loose: items(sidebar.loose, groups: sidebar.looseReviewGroups), looseReviewGroups: sidebar.looseReviewGroups)
    }

    /// A group whose name matches shows all its reviews.
    private func items(_ items: [ProjectItem], groups: [ReviewGroup]) -> [ProjectItem] {
        let named = Set(groups.filter { matches([$0.name]) }.flatMap(\.members))
        return items.filter { named.contains($0.member.key) || matches($0) }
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
