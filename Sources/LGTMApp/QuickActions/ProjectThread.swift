import Foundation
import LGTMSync

/// The first message of a thread started from a project instead of from one of its reviews.
struct ProjectThreadPrompt: Hashable, Sendable {
    var project: ProjectBrief
    var checkout: Checkout
    /// "main", when the clone knows it.
    var defaultBranch: String?
    /// The project's open PRs and trials.
    var items: [ProjectItem] = []

    func text(instructions: String) -> String {
        var sections = [header, rules, "## Task\n\n\(instructions.trimmingCharacters(in: .whitespacesAndNewlines))"]
        if !items.isEmpty { sections.append("## Open in this project\n\n" + items.map(Self.line).joined(separator: "\n")) }
        sections.append(project.section)
        return sections.joined(separator: "\n\n")
    }

    private var header: String {
        """
        New thread from LGTM in the project “\(project.name)”.

        - Repo: \(checkout.name), main checkout at \(checkout.path)
        \(project.headerLine)
        """
    }

    private var rules: String {
        let base = defaultBranch.map { "`origin/\($0)`" } ?? "the repo's default branch"
        return """
            You start in the main checkout, which other sessions share: leave its branch and its uncommitted changes alone. \
            Before changing any file, make a worktree on a new branch from an up-to-date \(base) and work there; to continue \
            one of the branches below, use its worktree or add one. The local-pr skill applies: finish a change as a branch \
            registered in LGTM, and don't push or open a PR unless the task asks for it.
            """
    }

    private static func line(_ item: ProjectItem) -> String {
        switch item {
        case .pullRequest(let pr): "- PR \(pr.url.absoluteString) “\(pr.title)”: `\(pr.headRef)`, \(pr.statusTitle.lowercased())"
        case .trial(let trial): "- Trial `\(trial.id)` “\(trial.title)”: `\(trial.branch)` in \(trial.repoPath)"
        }
    }

    /// "Rollout: Check the logs", from the first line of the instructions.
    static func title(project: String, instructions: String) -> String {
        let line = instructions.split(whereSeparator: \.isNewline).lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        return "\(project): \(line.count > 60 ? "\(line.prefix(60).trimmingCharacters(in: .whitespaces))…" : line)"
    }
}

extension [Checkout] {
    /// The repos of `items`, most recently active first, then those of `pullRequests`, the last added first.
    func used(by items: [ProjectItem], pullRequests: [String] = []) -> [Checkout] {
        let byName = Dictionary(map { ($0.name.lowercased(), $0) }) { first, _ in first }
        let byPath = Dictionary(map { ($0.path, $0) }) { first, _ in first }
        let open = items.sorted { $0.date > $1.date }.compactMap { item -> Checkout? in
            switch item {
            case .pullRequest(let pr): return byName[pr.repo.lowercased()]
            case .trial(let trial):
                let path = FilePaths.canonical(trial.repoPath)
                return byPath[path] ?? Checkout(name: URL(fileURLWithPath: path).lastPathComponent, path: path)
            }
        }
        let closed = pullRequests.reversed().compactMap { key in
            PullRequestRef.parse(key).flatMap { byName[$0.repo.lowercased()] }
        }
        var seen: Set<String> = []
        return (open + closed).filter { seen.insert($0.path).inserted }
    }
}

extension ProjectStore {
    /// The repos `group` touches, open work first.
    func checkouts(of group: ProjectGroup) -> [Checkout] {
        checkouts.used(by: group.items, pullRequests: group.project.pullRequests)
    }

    /// The repos of any project or open review; every clone when there are none. ~/Dev holds too many to list them all.
    var usedCheckouts: [Checkout] {
        let sidebar = store.allProjects
        let used = checkouts.used(by: sidebar.items, pullRequests: sidebar.groups.flatMap(\.project.pullRequests))
        return used.isEmpty ? checkouts : used
    }

    func threadCheckouts(for group: ProjectGroup) -> ThreadCheckouts {
        ThreadCheckouts(own: checkouts(of: group), all: usedCheckouts)
    }
}
