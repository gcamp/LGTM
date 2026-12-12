import CoreServices
import Foundation
import Observation

/// Mirrors ~/.prdesk/projects/*/project.json into AppStore.projects, keeps it live with FSEvents, and makes every edit.
/// Edits write the files atomically and never touch git.
@MainActor
@Observable
final class ProjectStore {
    /// Bumped on every change under ~/.prdesk/projects, so an open project page re-reads its NOTES.md.
    private(set) var notesRevision = 0
    /// Projects whose NOTES.md has more than the heading `create` writes.
    private(set) var projectsWithNotes: Set<ProjectID> = []
    private(set) var dismissed: Set<String> = []
    private(set) var isIndexing = false
    /// First prompts of sessions with no usable title, for naming their suggestion.
    private var firstPrompts: [String: String] = [:]

    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private var stream: FSEventStreamRef?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?

    init(store: AppStore) {
        self.store = store
    }

    /// Sessions that made two or more items no project holds yet.
    var suggestions: [ProjectSuggestion] {
        ProjectMembership.suggestions(
            loose: store.sidebar.loose, index: store.sessionIndex, dismissed: dismissed, firstPrompts: firstPrompts)
    }

    func start() {
        guard stream == nil else { return }
        try? FileManager.default.createDirectory(at: PRDeskPaths.projects, withIntermediateDirectories: true)
        startEventStream()
        reload()
        Task { await refreshIndex() }
    }

    func reload() {
        let projects = Self.loadProjects()
        if store.projects != projects { store.projects = projects }
        dismissed = Set(StateCoding.load([String].self, from: PRDeskPaths.dismissedSuggestions) ?? [])
        notesRevision += 1
        refreshProjectsWithNotes()
    }

    private func refreshProjectsWithNotes() {
        let ids = Set(store.projects.filter { Self.hasNotes(Self.notes($0.id), name: $0.name) }.map(\.id))
        if projectsWithNotes != ids { projectsWithNotes = ids }
    }

    /// Re-reads which session made each PR; only transcripts that changed since the last pass are scanned.
    func refreshIndex() async {
        guard !isIndexing else { return }
        isIndexing = true
        defer { isIndexing = false }
        let index = await SessionIndexer.shared.index()
        if store.sessionIndex != index { store.sessionIndex = index }
        let untitled = suggestions.map(\.sessionId).filter { index.titles[$0] == nil && firstPrompts[$0] == nil }
        guard !untitled.isEmpty else { return }
        firstPrompts.merge(await Self.firstPrompts(of: untitled)) { _, new in new }
    }

    @concurrent private nonisolated static func firstPrompts(of sessions: [String]) async -> [String: String] {
        var prompts: [String: String] = [:]
        for session in sessions { prompts[session] = SessionLocator.firstPrompt(of: session) }
        return prompts
    }

    // MARK: - Lookups

    func project(_ id: ProjectID) -> Project? {
        store.projects.first { $0.id == id }
    }

    func group(_ id: ProjectID) -> ProjectGroup? {
        store.sidebar.groups.first { $0.id == id } ?? project(id).map { ProjectGroup(project: $0, items: []) }
    }

    func project(forSession sessionId: String) -> Project? {
        ProjectMembership.project(forSession: sessionId, in: store.projects)
    }

    func project(forPullRequest key: String) -> Project? {
        let pr = store.remotePRs.first { $0.draftKey == key }
        return ProjectMembership.project(forPullRequest: key, creator: pr.flatMap(store.sessionIndex.creator), in: store.projects)
    }

    func project(for trial: LocalTrial) -> Project? {
        ProjectMembership.project(for: trial, in: store.projects)
    }

    func notesURL(for id: ProjectID) -> URL {
        PRDeskPaths.projectNotes(id)
    }

    // MARK: - Edits

    /// Records a session PRDesk started for the project, e.g. a quick action's.
    func addSession(_ sessionId: String, to id: ProjectID) {
        saveChanged(ProjectMembership.adding(session: sessionId, to: id, in: store.projects))
    }

    @discardableResult
    func create(name: String, members: [ProjectMember] = [], sessionIds: [String] = []) -> ProjectID? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let projectName = trimmed.isEmpty ? "New project" : trimmed
        let id = ProjectMembership.slug(for: projectName, taken: Set(store.projects.map(\.id)))
        let project = Project(id: id, name: projectName, createdAt: .now, sessionIds: sessionIds)
        do {
            try Self.save(project)
            let notes = PRDeskPaths.projectNotes(id)
            if !FileManager.default.fileExists(atPath: notes.path) {
                try Data("# \(projectName)\n".utf8).write(to: notes, options: .atomic)
            }
        } catch {
            store.lastError = "Couldn't create the project: \(error.localizedDescription)"
            return nil
        }
        reload()
        if !members.isEmpty { move(members, to: id) }
        return id
    }

    func rename(_ id: ProjectID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update(id) { $0.name = trimmed }
    }

    func setArchived(_ id: ProjectID, _ archived: Bool) {
        update(id) { $0.archived = archived }
    }

    /// Removes the project and its notes; its items go back to the loose list.
    func delete(_ id: ProjectID) {
        for var trial in TrialStore.loadRecords() where trial.projectId == id {
            trial.projectId = nil
            try? TrialStore.save(trial)
        }
        try? FileManager.default.removeItem(at: PRDeskPaths.projects.appendingPathComponent(id))
        reload()
    }

    /// Moves items into `target`, or out of every project when nil.
    func move(_ members: [ProjectMember], to target: ProjectID?) {
        var projects = store.projects
        for member in members {
            projects = ProjectMembership.move(member, session: session(of: member), to: target, in: projects)
            guard case .trial(let id) = member, var trial = TrialStore.record(id), trial.projectId != target else { continue }
            trial.projectId = target
            try? TrialStore.save(trial)
        }
        saveChanged(projects)
    }

    /// Folds `source` into `target`, appending its notes under its own heading.
    func merge(_ source: ProjectID, into target: ProjectID) {
        guard let from = project(source), project(target) != nil, source != target else { return }
        let sourceNotes = Self.notes(source).trimmingCharacters(in: .whitespacesAndNewlines)
        let merged = ProjectMembership.merge(source, into: target, in: store.projects)
        saveChanged(merged)
        if Self.hasNotes(sourceNotes, name: from.name) {
            let body = sourceNotes.replacing(/^# .*\n*/, with: "")
            saveNotes(target, Self.notes(target).trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n## From \(from.name)\n\n\(body)\n")
        }
        for var trial in TrialStore.loadRecords() where trial.projectId == source {
            trial.projectId = target
            try? TrialStore.save(trial)
        }
        try? FileManager.default.removeItem(at: PRDeskPaths.projects.appendingPathComponent(source))
        reload()
    }

    func accept(_ suggestion: ProjectSuggestion, name: String) -> ProjectID? {
        create(name: name, members: suggestion.members, sessionIds: [suggestion.sessionId])
    }

    func dismiss(_ suggestion: ProjectSuggestion) {
        dismissed.insert(suggestion.sessionId)
        try? StateCoding.save(dismissed.sorted(), to: PRDeskPaths.dismissedSuggestions)
    }

    /// Forgets dismissals and rescans, for "Suggest Projects Again".
    func resuggest() async {
        dismissed = []
        try? FileManager.default.removeItem(at: PRDeskPaths.dismissedSuggestions)
        await refreshIndex()
    }

    func saveNotes(_ id: ProjectID, _ text: String) {
        do {
            try Data(text.utf8).write(to: PRDeskPaths.projectNotes(id), options: .atomic)
        } catch {
            store.lastError = "Couldn't save the notes: \(error.localizedDescription)"
        }
        notesRevision += 1
        refreshProjectsWithNotes()
    }

    private func session(of member: ProjectMember) -> String? {
        switch member {
        case .trial(let id): return store.localTrials.first { $0.id == id }?.sessionId ?? TrialStore.record(id)?.sessionId
        case .pullRequest(let key): return store.remotePRs.first { $0.draftKey == key }.flatMap(store.sessionIndex.creator)
        }
    }

    private func update(_ id: ProjectID, _ change: (inout Project) -> Void) {
        guard var project = project(id) else { return }
        change(&project)
        saveChanged(store.projects.map { $0.id == id ? project : $0 })
    }

    private func saveChanged(_ projects: [Project]) {
        let before = Dictionary(store.projects.map { ($0.id, $0) }) { first, _ in first }
        for project in projects where before[project.id] != project {
            do {
                try Self.save(project)
            } catch {
                store.lastError = "Couldn't save project \(project.name): \(error.localizedDescription)"
            }
        }
        reload()
    }

    private func startEventStream() {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let projectStore = Unmanaged<ProjectStore>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { projectStore.scheduleReload() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [PRDeskPaths.projects.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags)
        else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.reload()
        }
    }

    // MARK: - Files

    /// Every project that decodes; one mid-write is picked up on the next event.
    nonisolated static func loadProjects() -> [Project] {
        let directories = (try? FileManager.default.contentsOfDirectory(at: PRDeskPaths.projects, includingPropertiesForKeys: nil)) ?? []
        return directories.compactMap { StateCoding.load(Project.self, from: $0.appendingPathComponent("project.json")) }
            .sorted { $0.id < $1.id }
    }

    nonisolated static func save(_ project: Project) throws {
        try StateCoding.save(project, to: PRDeskPaths.projectRecord(project.id))
    }

    nonisolated static func notes(_ id: ProjectID) -> String {
        (try? String(contentsOf: PRDeskPaths.projectNotes(id), encoding: .utf8)) ?? ""
    }

    nonisolated static func hasNotes(_ notes: String, name: String) -> Bool {
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != "# \(name)"
    }

    /// After publishing a trial: its project keeps the new PR, which outlives the trial record.
    nonisolated static func recordPublished(_ trial: LocalTrial, pullRequest key: String) {
        guard var project = ProjectMembership.project(for: trial, in: loadProjects()) else { return }
        project.trialIds.removeAll { $0 == trial.id }
        if !project.pullRequests.contains(key) { project.pullRequests.append(key) }
        try? save(project)
    }
}
