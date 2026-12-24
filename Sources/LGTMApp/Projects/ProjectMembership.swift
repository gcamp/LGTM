import Foundation

/// Which project each trial and PR belongs to, and the edits that move them; pure so it can be tested.
enum ProjectMembership {
    /// The trial's own `projectId`, else a project listing it, else the project its session works in.
    static func project(for trial: LocalTrial, in projects: [Project]) -> Project? {
        if let id = trial.projectId, let project = projects.first(where: { $0.id == id }) { return project }
        if let project = projects.first(where: { $0.trialIds.contains(trial.id) }) { return project }
        return trial.sessionId.flatMap { project(forSession: $0, claiming: trial.id, in: projects) }
    }

    /// A project listing the PR, else the project of the session that created it.
    static func project(forPullRequest key: String, creator: String?, in projects: [Project]) -> Project? {
        if let project = projects.first(where: { $0.pullRequests.contains(key) }) { return project }
        return creator.flatMap { project(forSession: $0, claiming: key, in: projects) }
    }

    /// The project a session works in; with `claiming`, skips projects that item was moved out of.
    static func project(forSession sessionId: String, claiming key: String? = nil, in projects: [Project]) -> Project? {
        projects.first { $0.sessionIds.contains(sessionId) && !(key.map($0.detached.contains) ?? false) }
    }

    /// Every trial and PR, grouped; PRs a trial mirrors are left out since the trial stands for them.
    static func grouping(
        projects: [Project], trials: [LocalTrial], pullRequests: [RemotePR], index: SessionIndex, includeArchived: Bool,
        sort: SidebarSort = .newest, reviewGroups: [ReviewGroup] = []
    ) -> SidebarGrouping {
        var itemsByProject: [ProjectID: [ProjectItem]] = [:]
        var loose: [ProjectItem] = []
        let mirrored = Set(trials.compactMap(\.draftPullRequest))
        for trial in trials {
            let item = ProjectItem.trial(trial)
            if let project = project(for: trial, in: projects) {
                itemsByProject[project.id, default: []].append(item)
            } else {
                loose.append(item)
            }
        }
        for pr in pullRequests where !mirrored.contains(pr.ref) {
            let item = ProjectItem.pullRequest(pr)
            if let project = project(forPullRequest: pr.id, creator: index.creator(of: pr), in: projects) {
                itemsByProject[project.id, default: []].append(item)
            } else {
                loose.append(item)
            }
        }
        let placed = place(reviewGroups, projects: itemsByProject, loose: loose)
        let groups = projects.filter { includeArchived || !$0.archived }
            .map {
                ProjectGroup(
                    project: $0, items: sidebarOrder(itemsByProject[$0.id] ?? [], by: sort), reviewGroups: placed[$0.id] ?? [])
            }
            .sorted {
                let (left, right) = sort == .priority ? ($0.priorityRank, $1.priorityRank) : (0, 0)
                return left != right ? left < right : ($0.lastActivity, $0.project.name) > ($1.lastActivity, $1.project.name)
            }
        return SidebarGrouping(groups: groups, loose: sidebarOrder(loose, by: sort), looseReviewGroups: placed[ProjectID?.none] ?? [])
    }

    /// Each group where most of its listed members are, the earliest member's place on a tie, so none spans projects
    /// however its members got there. Members elsewhere are left out but stay saved, as are closed PRs.
    private static func place(
        _ saved: [ReviewGroup], projects: [ProjectID: [ProjectItem]], loose: [ProjectItem]
    ) -> [ProjectID?: [ReviewGroup]] {
        guard !saved.isEmpty else { return [:] }
        var homes: [String: (project: ProjectID?, item: String)] = [:]
        func note(_ items: [ProjectItem], in project: ProjectID?) {
            for item in items {
                for key in item.groupKeys { homes[key] = (project, item.member.key) }
            }
        }
        for (id, items) in projects { note(items, in: id) }
        note(loose, in: nil)
        var result: [ProjectID?: [ReviewGroup]] = [:]
        for var group in saved {
            let listed = group.members.compactMap { homes[$0] }
            var counts: [ProjectID?: Int] = [:]
            for home in listed { counts[home.project, default: 0] += 1 }
            guard let most = counts.values.max(), let home = listed.first(where: { counts[$0.project] == most }) else { continue }
            group.members = unique(listed.filter { $0.project == home.project }.map(\.item))
            result[home.project, default: []].append(group)
        }
        return result
    }

    /// Newest first.
    static func sortedItems(_ items: [ProjectItem]) -> [ProjectItem] {
        items.sorted { $0.date > $1.date }
    }

    /// Newest first, or by priority and then newest, with each stack's PRs kept together.
    static func sidebarOrder(_ items: [ProjectItem], by sort: SidebarSort = .newest) -> [ProjectItem] {
        switch sort {
        case .newest: keepingStacksTogether(sortedItems(items))
        case .priority:
            keepingStacksTogether(items.sorted {
                $0.priorityRank != $1.priorityRank ? $0.priorityRank < $1.priorityRank : $0.date > $1.date
            })
        }
    }

    // MARK: - Suggestions

    /// Loose items grouped by the session that made them, for sessions that made at least two.
    static func suggestions(
        loose: [ProjectItem], index: SessionIndex, dismissed: Set<String>, firstPrompts: [String: String] = [:]
    ) -> [ProjectSuggestion] {
        var bySession: [String: [ProjectItem]] = [:]
        for item in loose {
            guard let session = session(of: item, index: index), !dismissed.contains(session) else { continue }
            bySession[session, default: []].append(item)
        }
        // Biggest first, then the most recently active.
        let ranked = bySession.filter { $0.value.count >= 2 }
            .map { (session: $0.key, items: sortedItems($0.value)) }
            .sorted { ($0.items.count, $0.items[0].date, $1.session) > ($1.items.count, $1.items[0].date, $0.session) }
        return ranked.map { session, items in
            ProjectSuggestion(
                sessionId: session,
                name: suggestedName(
                    titles: items.map(\.title), repos: items.map(\.repoName), sessionTitle: index.titles[session],
                    firstPrompt: firstPrompts[session]),
                members: items.map(\.member))
        }
    }

    static func session(of item: ProjectItem, index: SessionIndex) -> String? {
        switch item {
        case .trial(let trial): trial.sessionId
        case .pullRequest(let pr): index.creator(of: pr)
        }
    }

    private static let maxNameLength = 48
    /// Words that say nothing about a project, so titles sharing one don't name it.
    private static let genericWords: Set<String> = [
        "about", "after", "again", "against", "always", "before", "between", "instead", "through", "their", "there",
        "these", "those", "which", "while", "where", "without", "within", "every", "other", "should", "would", "could",
        "accept", "adding", "allow", "answer", "avoid", "block", "bound", "build", "change", "check", "clean", "create",
        "delete", "disable", "drop", "enable", "ensure", "fixes", "forbid", "handle", "ignore", "improve", "install",
        "limit", "merge", "moved", "prevent", "protect", "refuse", "reject", "remove", "rename", "replace", "require",
        "restrict", "return", "reuse", "scope", "serve", "simplify", "split", "store", "support", "switch", "update",
        "upgrade", "validate", "verify", "write",
    ]
    /// A session title of only these fits any repo's review, as "Code security review" does.
    private static let reviewWords: Set<String> = [
        "a", "an", "and", "any", "audit", "bug", "bugs", "can", "check", "code", "complete", "critical", "deep", "do",
        "find", "fix", "fixes", "for", "full", "help", "here", "hunt", "in", "instance", "issue", "issues", "me", "of",
        "please", "review", "security", "the", "this", "trials", "very", "vulnerabilities", "you",
    ]

    /// A short name: the titles' shared "scope:" prefix, else the session's title or first prompt, with the repo when
    /// that only asks for a review, else a word most titles share.
    static func suggestedName(
        titles: [String], repos: [String] = [], sessionTitle: String?, firstPrompt: String?
    ) -> String {
        if let prefix = commonScope(of: titles) { return prefix }
        if let title = sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            if words(in: title).allSatisfy(reviewWords.contains), let review = reviewKind(of: title) {
                return reviewName(review, repos: repos) ?? title
            }
            return title.count <= maxNameLength ? title : shortened(title)
        }
        if let prompt = firstPrompt.map(typedText), !prompt.isEmpty {
            let request = prompt.prefix { !".?!\n".contains($0) }
            if let name = reviewKind(of: String(request)).flatMap({ reviewName($0, repos: repos) }) { return name }
            return shortened(prompt)
        }
        if let theme = commonWord(in: titles) { return theme.prefix(1).uppercased() + theme.dropFirst() }
        return titles.first.map(shortened) ?? "Project"
    }

    /// "PageEditor security review", or "Security review of 4 repos" when no repo has most of the items.
    private static func reviewName(_ review: String, repos: [String]) -> String? {
        let byName = Dictionary(grouping: repos) { $0.lowercased() }
        if let main = byName.values.first(where: { $0.count * 2 > repos.count })?.first { return "\(main) \(review)" }
        return repos.isEmpty ? nil : review.prefix(1).uppercased() + review.dropFirst() + " of \(byName.count) repos"
    }

    /// The kind of review a title or prompt asks for.
    private static func reviewKind(of text: String) -> String? {
        let words = Set(words(in: text))
        if words.contains("security") {
            if words.contains("audit") { return "security audit" }
            if words.contains("review") { return "security review" }
        }
        if words.isSuperset(of: ["code", "review"]) { return "code review" }
        return words.isSuperset(of: ["bug", "hunt"]) ? "bug hunt" : nil
    }

    /// The prompt without the "[T3 Code: …]" note on who sent it.
    private static func typedText(_ prompt: String) -> String {
        prompt.replacing(/^\s*\[T3 Code:[^\]]*\]/, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func words(in text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "-" }.map(String.init)
    }

    /// "namedstruct 3.1 item 4: …" and "namedstruct 3.1 item 5: …" → "namedstruct 3.1".
    private static func commonScope(of titles: [String]) -> String? {
        let scopes = titles.map { title -> String? in
            guard let colon = title.firstIndex(of: ":") else { return nil }
            return title[..<colon].replacing(/\s+item\s+\d+$/.ignoresCase(), with: "")
                .trimmingCharacters(in: .whitespaces)
        }
        guard let first = scopes.first ?? nil, !first.isEmpty, first.count <= maxNameLength,
              scopes.allSatisfy({ $0?.lowercased() == first.lowercased() })
        else { return nil }
        return first
    }

    /// The most frequent long word, if more than half of the titles share it.
    private static func commonWord(in titles: [String]) -> String? {
        var counts: [String: Int] = [:]
        for title in titles {
            for word in Set(words(in: title)) where word.count >= 5 && !genericWords.contains(word) {
                counts[word, default: 0] += 1
            }
        }
        let shared = counts.filter { $0.value >= 2 && $0.value * 2 > titles.count }
        return shared.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
    }

    /// The first words, up to five, that fit.
    private static func shortened(_ text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard var short = words.first.map({ String($0.prefix(maxNameLength)) }) else { return text }
        for word in words.dropFirst().prefix(4) where short.count + 1 + word.count <= maxNameLength { short += " " + word }
        return short.count < words.joined(separator: " ").count ? short + "…" : short
    }

    // MARK: - Edits

    /// Moves `member` into `target` (nil: out of every project); projects its session is in stop claiming it.
    static func move(_ member: ProjectMember, session: String?, to target: ProjectID?, in projects: [Project]) -> [Project] {
        projects.map { original in
            var project = original
            switch member {
            case .trial(let id): project.trialIds.removeAll { $0 == id }
            case .pullRequest(let key): project.pullRequests.removeAll { $0 == key }
            }
            if project.id == target {
                switch member {
                case .trial(let id): project.trialIds.append(id)
                case .pullRequest(let key): project.pullRequests.append(key)
                }
                project.detached.removeAll { $0 == member.key }
            } else if let session, project.sessionIds.contains(session), !project.detached.contains(member.key) {
                project.detached.append(member.key)
            }
            return project
        }
    }

    static func adding(session sessionId: String, to id: ProjectID, in projects: [Project]) -> [Project] {
        projects.map { original in
            guard original.id == id, !original.sessionIds.contains(sessionId) else { return original }
            var project = original
            project.sessionIds.append(sessionId)
            return project
        }
    }

    /// `source`'s sessions and items folded into `target`; the result no longer contains `source`.
    static func merge(_ source: ProjectID, into target: ProjectID, in projects: [Project]) -> [Project] {
        guard source != target, let from = projects.first(where: { $0.id == source }) else { return projects }
        return projects.compactMap { original in
            guard original.id != source else { return nil }
            guard original.id == target else { return original }
            var project = original
            project.sessionIds = unique(project.sessionIds + from.sessionIds)
            project.trialIds = unique(project.trialIds + from.trialIds)
            project.pullRequests = unique(project.pullRequests + from.pullRequests)
            project.detached = unique(project.detached + from.detached)
                .filter { !project.trialIds.contains($0) && !project.pullRequests.contains($0) }
            project.createdAt = min(project.createdAt, from.createdAt)
            return project
        }
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }
}
