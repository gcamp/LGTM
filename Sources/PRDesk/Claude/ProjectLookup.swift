import Foundation

/// The project a quick action's PR or trial belongs to, and where its session is recorded.
protocol ProjectLookup: Sendable {
    /// `key` is "owner/name#n", lowercased like `RemotePR.draftKey`.
    func project(forPR key: String) -> Project?
    func project(forTrial id: TrialID) -> Project?
    func notesURL(for id: ProjectID) -> URL
    /// Appends `sessionId` to the project's `sessionIds` unless it is already there.
    func addSession(_ sessionId: String, to id: ProjectID) throws
}

/// Reads and writes ~/.prdesk/projects/*/project.json directly.
struct ProjectFileLookup: ProjectLookup {
    var root: URL = PRDeskPaths.projects

    func project(forPR key: String) -> Project? {
        preferringActive(projects().filter { $0.pullRequests.contains(key.lowercased()) })
    }

    func project(forTrial id: TrialID) -> Project? {
        let all = projects()
        if let listed = preferringActive(all.filter { $0.trialIds.contains(id) }) { return listed }
        guard let projectId = TrialStore.record(id)?.projectId else { return nil }
        return all.first { $0.id == projectId }
    }

    func notesURL(for id: ProjectID) -> URL {
        root.appendingPathComponent(id).appendingPathComponent("NOTES.md")
    }

    func addSession(_ sessionId: String, to id: ProjectID) throws {
        let url = recordURL(id)
        guard var project = StateCoding.load(Project.self, from: url) else { throw ProjectLookupError.missing(id) }
        guard !project.sessionIds.contains(sessionId) else { return }
        project.sessionIds.append(sessionId)
        try StateCoding.save(project, to: url)
    }

    private func recordURL(_ id: ProjectID) -> URL {
        root.appendingPathComponent(id).appendingPathComponent("project.json")
    }

    private func projects() -> [Project] {
        let directories = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return directories.compactMap { StateCoding.load(Project.self, from: $0.appendingPathComponent("project.json")) }
    }

    private func preferringActive(_ matches: [Project]) -> Project? {
        matches.first { !$0.archived } ?? matches.first
    }
}

enum ProjectLookupError: LocalizedError {
    case missing(ProjectID)

    var errorDescription: String? {
        switch self {
        case .missing(let id): "Project \(id) has no readable project.json."
        }
    }
}
