import CoreServices
import Foundation
import Observation

/// Mirrors the `projects` table into AppStore.projects and makes every edit; reloaded when the database reports a
/// change. FSEvents on the Projects folder only follow NOTES.md, which sessions edit directly.
@MainActor
@Observable
final class ProjectStore {
    /// Every project's NOTES.md, re-read on each change under the Projects folder, so pages never read the disk.
    private(set) var notesText: [ProjectID: String] = [:]
    /// Projects whose NOTES.md has more than the heading `create` writes.
    private(set) var projectsWithNotes: Set<ProjectID> = []
    private(set) var dismissed: Set<String> = []
    private(set) var isIndexing = false
    /// The last edit that couldn't be written, until the user dismisses it.
    var lastError: String?
    /// First prompts of sessions with no usable title, for naming their suggestion.
    private var firstPrompts: [String: String] = [:]

    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private let db: Database
    @ObservationIgnored private var stream: FSEventStreamRef?
    @ObservationIgnored private let reloads = Debouncer()
    @ObservationIgnored private let notesChanges = Debouncer()

    init(store: AppStore, db: Database = .shared) {
        self.store = store
        self.db = db
    }

    /// Sessions that made two or more items no project holds yet.
    var suggestions: [ProjectSuggestion] {
        ProjectMembership.suggestions(
            loose: store.sidebar.loose, index: store.sessionIndex, dismissed: dismissed, firstPrompts: firstPrompts)
    }

    func start() {
        guard stream == nil else { return }
        try? FileManager.default.createDirectory(at: ProjectRecords.notesFolder(in: db), withIntermediateDirectories: true)
        startEventStream()
        reload()
        Task { await refreshIndex() }
    }

    private var savedGroups: [ReviewGroup] = []

    // Session discovery and CLI edits can also change project ownership. Never expose a member
    // in the wrong scope, even before the next explicit edit. Keep unlisted PRs for later.
    var reviewGroups: [ReviewGroup] {
        guard !savedGroups.isEmpty else { return [] }
        let items = store.localTrials.map(ProjectItem.trial) + store.remotePRs.map(ProjectItem.pullRequest)
        let byKey = Dictionary(items.map { ($0.member.key, $0.target) }) { first, _ in first }
        return savedGroups.compactMap { saved in
            var group = saved
            group.members.removeAll { key in
                guard let target = byKey[key] else { return false }
                return store.project(for: target)?.id != saved.projectID
            }
            return group.members.isEmpty ? nil : group
        }
    }

    func reviewGroup(for item: ProjectItem) -> ReviewGroup? {
        savedGroups.first { $0.members.contains(item.member.key) && $0.projectID == store.project(for: item.target)?.id }
    }

    func changeGroup(_ old: ReviewGroup?, to new: ReviewGroup?) -> Bool {
        let added = Set(new?.members ?? []).subtracting(old?.members ?? [])
        guard old != nil || new != nil else { return false }
        let current = reviewGroups
        if let old, !current.contains(old) { return false }
        if let new, old == nil, savedGroups.contains(where: { $0.id == new.id }) { return false }
        if let new {
            guard old == nil || old?.projectID == new.projectID,
                  added.isSubset(of: store.sidebar.items.filter { store.project(for: $0.target)?.id == new.projectID }.map { $0.member.key }),
                  current.allSatisfy({ added.isDisjoint(with: $0.members) }) else { return false }
        }
        let saved = savedGroups.first { $0.id == old?.id }
        do {
            guard try ReviewGroups.replace(saved, with: new, in: db) else { return false }
            reload()
            return true
        } catch {
            lastError = "Couldn't save group: \(error.userMessage)"
            return false
        }
    }

    func reload() {
        do { savedGroups = try ReviewGroups.all(in: db) }
        catch { lastError = "Couldn't load groups: \(error.userMessage)" }
        let projects = Self.loadProjects(in: db)
        if store.projects != projects { store.projects = projects }
        dismissed = Self.loadDismissed(in: db)
        notesChanged()
    }

    func scheduleReload() {
        reloads.schedule { [weak self] in self?.reload() }
    }

    private func notesChanged() {
        let texts = Dictionary(store.projects.map { ($0.id, notes($0.id)) }) { first, _ in first }
        if notesText != texts { notesText = texts }
        let ids = Set(store.projects.filter { Self.hasNotes(texts[$0.id] ?? "", name: $0.name) }.map(\.id))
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
        store.project(forPullRequest: key)
    }

    func project(for trial: LocalTrial) -> Project? {
        store.project(for: trial)
    }

    func notesURL(for id: ProjectID) -> URL {
        ProjectRecords.notesURL(id, in: db)
    }

    /// The notes as last read, for views.
    func cachedNotes(_ id: ProjectID) -> String {
        notesText[id] ?? ""
    }

    func notes(_ id: ProjectID) -> String {
        (try? String(contentsOf: notesURL(for: id), encoding: .utf8)) ?? ""
    }

    // MARK: - Edits

    /// Records a session LGTM started for the project, e.g. a quick action's.
    func addSession(_ sessionId: String, to id: ProjectID) {
        saveChanged(ProjectMembership.adding(session: sessionId, to: id, in: store.projects))
    }

    @discardableResult
    func create(name: String, members: [ProjectMember] = [], sessionIds: [String] = []) -> ProjectID? {
        let id: ProjectID
        do {
            id = try ProjectRecords.create(name: name, sessionIds: sessionIds, in: db).id
        } catch {
            lastError = "Couldn't create the project: \(error.userMessage)"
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
        do {
            try ProjectRecords.delete(id, in: db)
        } catch {
            lastError = "Couldn't delete the project: \(error.userMessage)"
        }
        try? FileManager.default.removeItem(at: notesURL(for: id).deletingLastPathComponent())
        reload()
    }

    /// Moves items into `target`, or out of every project when nil.
    func move(_ members: [ProjectMember], to target: ProjectID?) {
        do {
            try ReviewGroups.move(Set(members.map(\.key)), to: target, in: db)
        } catch {
            lastError = "Couldn't move groups: \(error.userMessage)"
            return
        }
        var projects = store.projects
        for member in members {
            projects = ProjectMembership.move(member, session: session(of: member), to: target, in: projects)
            guard case .trial(let id) = member, var trial = try? TrialRecords.record(id, in: db), trial.projectId != target else { continue }
            trial.projectId = target
            saveTrial(trial)
            if let index = store.localTrials.firstIndex(where: { $0.id == id }) { store.localTrials[index] = trial }
        }
        saveChanged(projects)
    }

    /// Sets the trials' priority, or clears it when nil. Shown at once; the reload that follows confirms it.
    func setPriority(_ priority: TrialPriority?, for ids: [TrialID]) {
        for id in ids {
            do {
                let trial = try TrialRecords.update(id, priority: .some(priority), in: db)
                if let index = store.localTrials.firstIndex(where: { $0.id == id }) { store.localTrials[index].priority = trial.priority }
            } catch {
                lastError = "Couldn't set the priority: \(error.userMessage)"
            }
        }
    }

    /// Folds `source` into `target`, appending its notes under its own heading.
    func merge(_ source: ProjectID, into target: ProjectID) {
        guard let from = project(source), project(target) != nil, source != target else { return }
        let sourceNotes = notes(source).trimmingCharacters(in: .whitespacesAndNewlines)
        let merged = ProjectMembership.merge(source, into: target, in: store.projects)
        saveChanged(merged)
        if Self.hasNotes(sourceNotes, name: from.name) {
            let body = sourceNotes.replacing(/^# .*\n*/, with: "")
            saveNotes(target, notes(target).trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n## From \(from.name)\n\n\(body)\n")
        }
        for var trial in (try? TrialRecords.all(in: db)) ?? [] where trial.projectId == source {
            trial.projectId = target
            saveTrial(trial)
        }
        do {
            try db.execute("UPDATE review_groups SET project_id = ? WHERE project_id = ?", target, source)
        } catch {
            lastError = error.userMessage
            return
        }
        delete(source)
    }

    func accept(_ suggestion: ProjectSuggestion, name: String) -> ProjectID? {
        create(name: name, members: suggestion.members, sessionIds: [suggestion.sessionId])
    }

    @discardableResult
    func dismiss(_ suggestion: ProjectSuggestion) -> Bool {
        do {
            try db.execute("INSERT OR IGNORE INTO dismissed_suggestions (session_id) VALUES (?)", suggestion.sessionId)
            dismissed.insert(suggestion.sessionId)
            return true
        } catch {
            lastError = "Couldn't dismiss the suggestion: \(error.userMessage)"
            return false
        }
    }

    /// Forgets dismissals and rescans, for "Suggest Projects Again".
    func resuggest() async {
        dismissed = []
        do {
            try db.execute("DELETE FROM dismissed_suggestions")
        } catch {
            lastError = "Couldn't forget the dismissed suggestions: \(error.userMessage)"
        }
        await refreshIndex()
    }

    func saveNotes(_ id: ProjectID, _ text: String) {
        do {
            try Data(text.utf8).write(to: notesURL(for: id), options: .atomic)
        } catch {
            lastError = "Couldn't save the notes: \(error.userMessage)"
        }
        notesChanged()
    }

    private func session(of member: ProjectMember) -> String? {
        switch member {
        case .trial(let id): return store.trial(id)?.sessionId ?? TrialStore.record(id)?.sessionId
        case .pullRequest(let key): return store.remotePRs.first { $0.id == key }.flatMap(store.sessionIndex.creator)
        }
    }

    private func saveTrial(_ trial: LocalTrial) {
        do {
            try TrialRecords.save(trial, in: db)
        } catch {
            lastError = "Couldn't move \(trial.title): \(error.userMessage)"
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
                try ProjectRecords.save(project, in: db)
            } catch {
                lastError = "Couldn't save project \(project.name): \(error.userMessage)"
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
            MainActor.assumeIsolated { projectStore.scheduleNotesChanged() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [ProjectRecords.notesFolder(in: db).path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags)
        else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    private func scheduleNotesChanged() {
        notesChanges.schedule { [weak self] in self?.notesChanged() }
    }

    // MARK: - Database

    nonisolated static func loadProjects(in db: Database = .shared) -> [Project] {
        (try? ProjectRecords.all(in: db)) ?? []
    }

    nonisolated static func loadDismissed(in db: Database = .shared) -> Set<String> {
        Set(((try? db.query("SELECT session_id FROM dismissed_suggestions")) ?? []).compactMap { $0.string("session_id") })
    }

    nonisolated static func hasNotes(_ notes: String, name: String) -> Bool {
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != "# \(name)"
    }

    /// After publishing a trial: its project keeps the new PR, which outlives the trial record.
    nonisolated static func recordPublished(_ trial: LocalTrial, pullRequest key: String) {
        try? ReviewGroups.published(trial.id, as: key)
        guard var project = ProjectMembership.project(for: trial, in: loadProjects()) else { return }
        project.trialIds.removeAll { $0 == trial.id }
        if !project.pullRequests.contains(key) { project.pullRequests.append(key) }
        try? ProjectRecords.save(project)
    }
}
