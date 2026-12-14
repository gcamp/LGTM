import Foundation

/// The sidebar's search: every word must appear in a row's title, branch, repo or `owner/repo#n`, or its project's name.
struct SidebarSearch: Equatable {
    private let words: [String]

    init(_ query: String) {
        words = query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    var isActive: Bool { !words.isEmpty }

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

    func matches(_ item: ProjectItem) -> Bool {
        var fields = [item.title, item.branch, item.reference ?? ""]
        if case .trial(let trial) = item { fields.append(URL(fileURLWithPath: trial.repoPath).lastPathComponent) }
        return matches(fields)
    }

    func matches(_ item: InboxItem) -> Bool {
        matches([item.title, item.repo] + (item.number.map { ["#\($0)"] } ?? []))
    }

    private func matches(_ fields: [String]) -> Bool {
        words.allSatisfy { word in fields.contains { $0.localizedCaseInsensitiveContains(word) } }
    }
}
