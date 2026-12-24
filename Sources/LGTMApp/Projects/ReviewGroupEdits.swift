import Foundation

enum ReviewGroupError: Error, CustomStringConvertible, Equatable {
    case tooFew
    case acrossProjects
    case gone
    case unlisted

    var description: String {
        switch self {
        case .tooFew: "A group needs at least two reviews."
        case .acrossProjects: "A group stays inside one project, or outside all of them. Move its reviews together first."
        case .gone: "That group no longer exists."
        case .unlisted: "One of the reviews is no longer listed."
        }
    }
}

/// Every edit to the groups. One left with fewer than two listed reviews goes away.
extension ProjectStore {
    /// Takes the reviews out of any group they were in. An empty name is made up from their titles.
    @discardableResult
    func createGroup(id: ReviewGroup.ID = UUID(), name: String = "", of targets: [ReviewTarget]) throws -> ReviewGroup.ID {
        let items = try listed(targets)
        guard items.count > 1 else { throw ReviewGroupError.tooFew }
        _ = try sharedProject(of: items)
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = typed.isEmpty
            ? ProjectMembership.suggestedName(titles: items.map(\.title), sessionTitle: nil, firstPrompt: nil) : typed
        try editGroups {
            try detach(items)
            try ReviewGroups.create(ReviewGroup(id: id, name: title, members: items.map(\.member.key)), in: db)
        }
        return id
    }

    func add(_ targets: [ReviewTarget], toGroup id: ReviewGroup.ID) throws {
        guard let group = store.allProjects.reviewGroup(id) else { throw ReviewGroupError.gone }
        let added = try listed(targets).filter { !group.members.contains($0.member.key) }
        guard !added.isEmpty else { return }
        _ = try sharedProject(of: store.items(of: group) + added)
        try editGroups {
            try detach(added)
            try ReviewGroups.add(added.map(\.member.key), to: id, in: db)
        }
    }

    func removeFromGroup(_ targets: [ReviewTarget]) throws {
        let items = targets.compactMap(store.sidebarItem)
        try editGroups { try detach(items) }
    }

    func renameGroup(_ id: ReviewGroup.ID, to name: String) throws {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        guard let group = store.savedGroups.first(where: { $0.id == id }) else { throw ReviewGroupError.gone }
        if group.name != title { try editGroups { try ReviewGroups.rename(id, to: title, in: db) } }
    }

    /// Removes the group; its reviews stay where they are.
    func ungroup(_ id: ReviewGroup.ID) throws {
        try editGroups { try ReviewGroups.delete(id, in: db) }
    }

    /// Reviews moving to another project leave their group, unless all of it moves.
    func leaveGroups(moving members: [ProjectMember], to target: ProjectID?) throws {
        let moving = Set(members.map(\.key))
        let leaving = store.allProjects.reviewGroups.flatMap { group -> [ProjectItem] in
            guard !moving.isSuperset(of: group.members) else { return [] }
            return store.items(of: group).filter {
                moving.contains($0.member.key) && store.project(for: $0.target)?.id != target
            }
        }
        if !leaving.isEmpty { try editGroups { try detach(leaving) } }
    }

    /// Runs an edit from a view, whose error shows in the sidebar's status.
    func attempt(_ edit: () throws -> Void) {
        do {
            try edit()
        } catch {
            lastError = "Couldn't change the group: \(error.userMessage)"
        }
    }

    private func editGroups(_ edit: () throws -> Void) throws {
        try db.transaction(edit)
        db.notifyChanged()
        reload()
    }

    private func detach(_ items: [ProjectItem]) throws {
        let leaving = Set(items.map(\.member.key))
        for group in store.allProjects.reviewGroups where !leaving.isDisjoint(with: group.members) {
            if Set(group.members).subtracting(leaving).count < 2 { try ReviewGroups.delete(group.id, in: db) }
        }
        try ReviewGroups.remove(items.flatMap(\.groupKeys), in: db)
    }

    private func listed(_ targets: [ReviewTarget]) throws -> [ProjectItem] {
        var seen: Set<ReviewTarget> = []
        return try targets.filter { seen.insert($0).inserted }.map { target in
            guard let item = store.sidebarItem(target) else { throw ReviewGroupError.unlisted }
            return item
        }
    }

    private func sharedProject(of items: [ProjectItem]) throws -> ProjectID? {
        let homes = Set(items.map { store.project(for: $0.target)?.id })
        guard homes.count == 1, let home = homes.first else { throw ReviewGroupError.acrossProjects }
        return home
    }
}

extension AppStore {
    /// A listed group's reviews, in the order they were added.
    func items(of group: ReviewGroup) -> [ProjectItem] {
        group.members.compactMap { key in
            if let trial = trial(key) { return .trial(trial) }
            return PullRequestRef.parse(key).flatMap { listedPR(.pullRequest($0)) }.map(ProjectItem.pullRequest)
        }
    }

    func reviewGroup(containing target: ReviewTarget) -> ReviewGroup? {
        guard let key = sidebarItem(target)?.member.key else { return nil }
        return sidebar.reviewGroups.first { $0.members.contains(key) }
    }

    /// Snoozed until others of their own group merge. They stay with it, where what they wait for shows.
    var snoozedOnGroup: Set<ReviewTarget> {
        let mirrors = localTrials.compactMap { trial in trial.draftPullRequest.map { [trial.id, $0.key] } }
        return Set(savedGroups.flatMap { group in
            var keys = Set(group.members)
            for pair in mirrors where !keys.isDisjoint(with: pair) { keys.formUnion(pair) }
            return keys.filter { snoozes[$0]?.waitsOnly(on: keys) == true }.compactMap(ReviewTarget.init(snoozeKey:))
        })
    }

    func progress(of group: ReviewGroup) -> ShipProgress {
        let items = items(of: group)
        let ready = items.filter {
            if case .pullRequest(let pr) = $0 { pr.section == .readyToMerge } else { false }
        }
        return ShipProgress(total: items.count, unpublished: items.filter { isPublishable($0.target) }.count, ready: ready.count)
    }
}
