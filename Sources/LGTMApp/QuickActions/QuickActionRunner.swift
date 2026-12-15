import Foundation
import Observation

/// One entry of `git worktree list --porcelain`.
struct WorktreeEntry: Hashable, Sendable {
    var path: String
    var branch: String?     // short name; nil when detached or bare
    var locked = false
}

/// Where a quick action's session works.
enum WorkingDirectory: Hashable, Sendable {
    /// A checkout already on `branch`.
    case existing(path: String, branch: String)
    /// A new worktree on `branch`; with an `upstream`, the branch is created from origin/<upstream> and tracks it.
    case create(path: String, branch: String, upstream: String?)

    var path: String {
        switch self {
        case .existing(let path, _): path
        case .create(let path, _, _): path
        }
    }

    /// The local branch the session commits on.
    var branch: String {
        switch self {
        case .existing(_, let branch): branch
        case .create(_, let branch, _): branch
        }
    }
}

/// What the planner knows about a clone's checkouts and branches.
struct CloneState: Hashable, Sendable {
    var worktrees: [WorktreeEntry] = []
    /// Worktrees with uncommitted changes.
    var dirty: Set<String> = []
    /// Local branch → its upstream, e.g. "origin/gcamp/fix"; "" when it has none.
    var branches: [String: String] = [:]
    /// Paths already taken on disk.
    var occupied: Set<String> = []
}

/// Picks the checkout a session works in without ever switching the branch of an existing one, or touching one
/// that is dirty, locked or the clone's main checkout.
enum WorktreePlanner {
    static let ownBranchPrefix = "lgtm/"
    static let ownWorktreePrefix = "lgtm-"

    static func parse(porcelain: String) -> [WorktreeEntry] {
        var entries: [WorktreeEntry] = []
        for block in porcelain.components(separatedBy: "\n\n") {
            var entry: WorktreeEntry?
            for line in block.split(separator: "\n") {
                if line.hasPrefix("worktree ") {
                    entry = WorktreeEntry(path: String(line.dropFirst("worktree ".count)))
                } else if line.hasPrefix("branch refs/heads/") {
                    entry?.branch = String(line.dropFirst("branch refs/heads/".count))
                } else if line == "locked" || line.hasPrefix("locked ") || line == "prunable" || line.hasPrefix("prunable ") {
                    entry?.locked = true
                }
            }
            if let entry { entries.append(entry) }
        }
        return entries
    }

    /// `for-each-ref` lines of "<branch>\t<upstream>" as local branch → upstream, "" when it has none.
    static func parse(refs: String) -> [String: String] {
        var branches: [String: String] = [:]
        for line in refs.split(separator: "\n") {
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            branches[String(fields[0])] = fields.count > 1 ? String(fields[1]) : ""
        }
        return branches
    }

    static let refsFormat = ["git", "for-each-ref", "--format=%(refname:short)%09%(upstream:short)", "refs/heads/"]

    /// "lgtm/<branch>" or "lgtm/<branch>-<n>" tracking origin/<branch>: what LGTM creates when `branch` is checked out
    /// where it can't work.
    static func isOwnBranch(_ local: String, for branch: String, upstream: String?) -> Bool {
        guard upstream == "origin/\(branch)", local.hasPrefix(ownBranchPrefix + branch) else { return false }
        let suffix = local.dropFirst(ownBranchPrefix.count + branch.count)
        return suffix.isEmpty || (suffix.hasPrefix("-") && (Int(suffix.dropFirst()) ?? 0) >= 2)
    }

    /// "gcamp/fix ci" → "gcamp-fix-ci".
    static func slug(_ branch: String) -> String {
        String(branch.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-" ? $0 : "-" })
    }

    /// A PR prefers a clean lgtm-* worktree, then a clean one on `branch`, else a new one (on an `lgtm/` branch if
    /// `branch` is checked out elsewhere). Trials have no remote, so they keep their checkout even when dirty.
    static func plan(branch: String, clone: String, state: CloneState, pushesToOrigin: Bool) -> WorkingDirectory {
        let onBranch = state.worktrees.filter { $0.branch == branch }
        let base = "\(clone)/.claude/worktrees/\(ownWorktreePrefix)\(slug(branch))"
        let taken = state.occupied.union(state.worktrees.map(\.path))
        guard pushesToOrigin else {
            if let linked = onBranch.first(where: { $0.path != clone }) { return .existing(path: linked.path, branch: branch) }
            if !onBranch.isEmpty { return .existing(path: clone, branch: branch) }
            let path = freePath(base, suffix: 1, taken: taken)
            return .create(path: path, branch: branch, upstream: nil)
        }
        let usable = state.worktrees.filter { $0.path != clone && !$0.locked && !state.dirty.contains($0.path) }
        if let own = usable.first(where: { isOwn($0, for: branch, state: state) }), let ownBranch = own.branch {
            return .existing(path: own.path, branch: ownBranch)
        }
        if let linked = usable.first(where: { $0.branch == branch }) { return .existing(path: linked.path, branch: branch) }
        if onBranch.isEmpty {
            let path = freePath(base, suffix: 1, taken: taken)
            return .create(path: path, branch: branch, upstream: state.branches[branch] == nil ? branch : nil)
        }
        var suffix = 1
        while true {
            let path = suffixed(base, suffix)
            let ownBranch = suffixed("\(ownBranchPrefix)\(branch)", suffix)
            if !taken.contains(path) && state.branches[ownBranch] == nil {
                return .create(path: path, branch: ownBranch, upstream: branch)
            }
            suffix += 1
        }
    }

    /// A worktree LGTM made for `branch`: on the branch itself, or on an `lgtm/` branch tracking it.
    private static func isOwn(_ entry: WorktreeEntry, for branch: String, state: CloneState) -> Bool {
        guard URL(fileURLWithPath: entry.path).lastPathComponent.hasPrefix(ownWorktreePrefix), let local = entry.branch else {
            return false
        }
        return local == branch || (local.hasPrefix(ownBranchPrefix) && state.branches[local] == "origin/\(branch)")
    }

    private static func freePath(_ base: String, suffix: Int, taken: Set<String>) -> String {
        var suffix = suffix
        while taken.contains(suffixed(base, suffix)) { suffix += 1 }
        return suffixed(base, suffix)
    }

    /// "base" for 1, "base-2" for 2.
    private static func suffixed(_ base: String, _ suffix: Int) -> String {
        suffix == 1 ? base : "\(base)-\(suffix)"
    }
}

/// What a run will do and where, before it starts.
struct QuickActionPlan: Hashable, Sendable {
    var prompt: QuickActionPrompt
    var clone: String
    var directory: WorkingDirectory
    /// Why the run can't start here: a trial's worktree with uncommitted changes.
    var problem: String?

    var action: QuickAction { prompt.action }
    var subject: QuickActionSubject { prompt.subject }
}

/// A quick action's background session, a row of `quick_action_runs`.
struct QuickActionRun: Codable, Hashable, Identifiable, Sendable {
    enum Phase: String, Codable, Sendable { case working, blocked, finished, ended }

    var id: String { jobId }
    var jobId: String
    var sessionId: String?
    var action: QuickAction
    var target: ReviewTarget
    var title: String
    var url: URL?
    var directory: String
    /// The clone root the session started in; nil for runs recorded before sessions started there.
    var sessionDirectory: String?
    var projectId: ProjectID?
    var startedAt: Date
    var phase: Phase
    var finishedAt: Date?
    var dismissed: Bool?
    /// The app running the session, whose thread id `jobId` is for T3; nil for runs recorded before T3, all Claude.
    var app: AgentApp? = nil

    var owner: AgentApp { app ?? .claude }
    var isActive: Bool { phase == .working || phase == .blocked }

    var statusTitle: String {
        switch phase {
        case .working: action.runningLabel
        case .blocked: "\(action.title) is waiting for input"
        case .finished: "\(action.title) finished"
        case .ended: "\(action.title) session ended"
        }
    }
}

/// A run between the click and its session starting, or the reason it didn't start.
struct QuickActionLaunch: Hashable, Sendable {
    var action: QuickAction
    var error: String?
}

enum QuickActionError: LocalizedError {
    case noClone(String)
    case blocked(String)
    case alreadyRunning(String)

    var errorDescription: String? {
        switch self {
        case .noClone(let repo): "No local clone of \(repo) in ~/Dev."
        case .blocked(let problem): problem
        case .alreadyRunning(let label): "A quick action is already running here (\(label))"
        }
    }
}

/// Starts quick actions and follows their sessions through `claude agents --json --all`, or `t3 thread show`.
@MainActor
@Observable
final class QuickActionRunner {
    static let pollInterval: Duration = .seconds(4)
    /// A new job can read idle for a moment before it picks up its first message.
    nonisolated static let startupGrace: TimeInterval = 10
    static let keptRuns = 200

    private(set) var runs: [QuickActionRun]
    private(set) var launches: [ReviewTarget: QuickActionLaunch] = [:]
    /// Why T3 couldn't be asked about a run's thread, by job id; kept after the run is given up as ended.
    private(set) var problems: [String: String] = [:]
    @ObservationIgnored private var outages = T3Outages()
    @ObservationIgnored private let projects: any ProjectLookup
    @ObservationIgnored private let db: Database
    /// Model override for debug runs, e.g. "haiku".
    @ObservationIgnored var model: String?
    /// App override for debug runs; the setting otherwise.
    @ObservationIgnored var agentApp: AgentApp?
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    init(projects: any ProjectLookup, db: Database = .shared) {
        self.projects = projects
        self.db = db
        runs = QuickActionRuns.load(in: db)
    }

    /// The newest run on `target` the user hasn't dismissed.
    func latestRun(for target: ReviewTarget) -> QuickActionRun? {
        runs.last { $0.target == target && $0.dismissed != true }
    }

    func activeRun(for target: ReviewTarget) -> QuickActionRun? {
        runs.last { $0.target == target && $0.isActive }
    }

    func project(for subject: QuickActionSubject) -> Project? {
        switch subject {
        case .pullRequest(let pr): projects.project(forPullRequest: pr.draftKey)
        case .trial(let trial): projects.project(for: trial)
        }
    }

    /// Follows runs that were still going when LGTM last quit.
    func resumeTracking() {
        if runs.contains(where: \.isActive) { startPolling() }
    }

    /// Whether a run is starting or running on `target`, so another can't start.
    func isBusy(_ target: ReviewTarget) -> Bool {
        activeRun(for: target) != nil || (launches[target].map { $0.error == nil } ?? false)
    }

    /// Prepares and starts `action` without confirmation; progress and errors show in `launches`.
    func launch(_ action: QuickAction, on subject: QuickActionSubject, instructions: String = "") {
        let target = subject.reviewTarget
        guard !isBusy(target) else { return }
        launches[target] = QuickActionLaunch(action: action)
        Task { await prepareAndStart(action, on: subject, instructions: instructions) }
    }

    /// Starts a plan whose prompt the user edited.
    func launch(_ plan: QuickActionPlan, prompt: String) {
        let target = plan.subject.reviewTarget
        guard !isBusy(target) else { return }
        launches[target] = QuickActionLaunch(action: plan.action)
        Task { await startLaunched(plan, prompt: prompt) }
    }

    func dismissLaunch(on target: ReviewTarget) {
        launches[target] = nil
    }

    private func prepareAndStart(_ action: QuickAction, on subject: QuickActionSubject, instructions: String) async {
        do {
            let plan = try await prepare(action, on: subject)
            await startLaunched(plan, prompt: plan.prompt.text(instructions: instructions))
        } catch {
            launches[subject.reviewTarget] = QuickActionLaunch(action: action, error: error.userMessage)
        }
    }

    private func startLaunched(_ plan: QuickActionPlan, prompt: String) async {
        let target = plan.subject.reviewTarget
        do {
            _ = try await start(plan, prompt: prompt)
        } catch {
            launches[target] = QuickActionLaunch(action: plan.action, error: error.userMessage)
        }
    }

    func dismiss(_ run: QuickActionRun) {
        guard let index = runs.firstIndex(where: { $0.id == run.id }) else { return }
        runs[index].dismissed = true
        // A run T3 can't answer for is still active; dismissing it gives up on it so the target is free again.
        if runs[index].isActive {
            runs[index].phase = .ended
            runs[index].finishedAt = .now
        }
        problems[run.jobId] = nil
        save()
    }

    /// Gathers the prompt's context and picks the working directory; reads only, so it is safe for previews.
    func prepare(_ action: QuickAction, on subject: QuickActionSubject) async throws -> QuickActionPlan {
        let brief = project(for: subject).map(brief(of:))
        return try await Self.plan(action, on: subject, project: brief)
    }

    @concurrent private static func plan(
        _ action: QuickAction, on subject: QuickActionSubject, project: ProjectBrief?
    ) async throws -> QuickActionPlan {
        let clone: String
        switch subject {
        case .pullRequest(let pr):
            guard let found = RepoLocator.clone(of: pr.repo) else { throw QuickActionError.noClone(pr.repo) }
            clone = FilePaths.canonical(found)
        case .trial(let trial):
            clone = FilePaths.canonical(trial.repoPath)
        }
        let pushesToOrigin = subject.pullRequest != nil
        let directory = try await resolveDirectory(branch: subject.branch, clone: clone, pushesToOrigin: pushesToOrigin)
        var problem: String?
        if !pushesToOrigin, case .existing(let path, _) = directory, await hasUncommittedChanges(path) {
            problem = "\(path) has uncommitted changes; commit or stash them first."
        }
        let details = try await QuickActionGathering.details(for: action, subject: subject)
        let prompt = QuickActionPrompt(
            action: action, subject: subject, project: project, details: details, localBranch: directory.branch)
        return QuickActionPlan(prompt: prompt, clone: clone, directory: directory, problem: problem)
    }

    /// Creates the worktree if needed, starts the session and records the run.
    func start(_ plan: QuickActionPlan, prompt: String) async throws -> QuickActionRun {
        if let problem = plan.problem { throw QuickActionError.blocked(problem) }
        let target = plan.subject.reviewTarget
        if let running = activeRun(for: target) { throw QuickActionError.alreadyRunning(running.action.runningLabel) }
        let directory = try await Self.materialize(plan.directory, clone: plan.clone)
        let name = "\(plan.action.title): \(plan.subject.title)"
        let started: BackgroundRun
        switch agentApp ?? AgentApp.preferred {
        case .claude:
            started = try await BackgroundSessions.start(
                message: prompt, worktree: directory, branch: plan.directory.branch, clone: plan.clone, name: name, model: model)
        case .t3:
            started = try await T3Threads.start(message: prompt, worktree: directory, clone: plan.clone, title: name, model: model)
        }
        let project = project(for: plan.subject)
        if let project, let sessionId = started.sessionId {
            projects.addSession(sessionId, to: project.id)
        }
        let run = QuickActionRun(
            jobId: started.jobId, sessionId: started.sessionId, action: plan.action, target: target, title: plan.subject.title,
            url: plan.subject.url, directory: directory, sessionDirectory: started.directory, projectId: project?.id,
            startedAt: .now, phase: .working, app: started.app)
        runs = Array((runs + [run]).suffix(Self.keptRuns))
        launches[target] = nil
        save()
        startPolling()
        return run
    }

    private func brief(of project: Project) -> ProjectBrief {
        let url = projects.notesURL(for: project.id)
        let notes = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return ProjectBrief(id: project.id, name: project.name, notesPath: url.path, notes: notes)
    }

    // MARK: - Working directory

    static func resolveDirectory(branch: String, clone: String, pushesToOrigin: Bool) async throws -> WorkingDirectory {
        let state = try await cloneState(branch: branch, clone: clone)
        return WorktreePlanner.plan(branch: branch, clone: clone, state: state, pushesToOrigin: pushesToOrigin)
    }

    /// Reads only: the worktrees, which of those the planner may pick are dirty, and the local branches.
    private static func cloneState(branch: String, clone: String) async throws -> CloneState {
        var state = CloneState()
        let porcelain = try await Shell.run(["git", "worktree", "list", "--porcelain"], in: clone)
        state.worktrees = WorktreePlanner.parse(porcelain: porcelain).map {
            WorktreeEntry(path: FilePaths.canonical($0.path), branch: $0.branch, locked: $0.locked)
        }
        state.branches = WorktreePlanner.parse(refs: try await Shell.run(WorktreePlanner.refsFormat, in: clone))
        for entry in state.worktrees where isCandidate(entry, branch: branch, clone: clone, branches: state.branches) {
            if await hasUncommittedChanges(entry.path) { state.dirty.insert(entry.path) }
        }
        let parent = URL(fileURLWithPath: clone).appendingPathComponent(".claude/worktrees")
        let existing = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        state.occupied = Set(existing.map { parent.appendingPathComponent($0).path })
        return state
    }

    /// Worktrees whose dirtiness matters: linked ones on the branch or on a branch tracking it.
    private static func isCandidate(_ entry: WorktreeEntry, branch: String, clone: String, branches: [String: String]) -> Bool {
        guard entry.path != clone, !entry.locked, let local = entry.branch else { return false }
        return local == branch || branches[local] == "origin/\(branch)"
    }

    /// Untracked files don't count: they are often build output a session can work around.
    private static func hasUncommittedChanges(_ path: String) async -> Bool {
        let status = try? await Shell.run(["git", "status", "--porcelain", "--untracked-files=no"], in: path)
        return status.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? true
    }

    static func materialize(_ directory: WorkingDirectory, clone: String) async throws -> String {
        guard case .create(let path, let branch, let upstream) = directory else { return directory.path }
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        if let upstream {
            try await Shell.run(["git", "fetch", "origin", upstream], in: clone)
            try await Shell.run(["git", "worktree", "add", "--track", "-b", branch, path, "origin/\(upstream)"], in: clone)
        } else {
            try await Shell.run(["git", "worktree", "add", path, branch], in: clone)
        }
        return path
    }

    // MARK: - Tracking

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard let self, await self.poll() else { return }
            }
        }
    }

    /// Updates every active run; returns false, ending the loop, once none is left.
    private func poll() async -> Bool {
        let active = runs.filter(\.isActive)
        let entries = active.contains { $0.owner == .claude } ? await BackgroundSessions.agents() : []
        var states: [String: BackgroundState] = [:]
        for run in active {
            switch run.owner {
            case .claude: states[run.jobId] = entries.first { $0.id == run.jobId }?.backgroundState ?? .gone
            case .t3:
                guard outages.shouldPoll(run.jobId) else { continue }
                states[run.jobId] = settle(run.jobId, poll: await T3Threads.state(of: run.jobId))
            }
        }
        var changed = fillThreadSessions()
        for index in runs.indices where runs[index].isActive {
            guard let state = states[runs[index].jobId] else { continue }
            let phase = Self.phase(for: state, startedAt: runs[index].startedAt)
            guard phase != runs[index].phase else { continue }
            runs[index].phase = phase
            if !runs[index].isActive { runs[index].finishedAt = .now }
            notify(runs[index])
            changed = true
        }
        if changed { save() }
        guard runs.contains(where: \.isActive) else {
            pollTask = nil
            return false
        }
        return true
    }

    /// A T3 run's state, or nil while T3 is unreachable; after a minute of that the run counts as ended.
    private func settle(_ jobId: String, poll: T3ThreadPoll) -> BackgroundState? {
        switch poll {
        case .state(let state):
            outages.succeed(jobId)
            problems[jobId] = nil
            return state
        case .unreachable(let reason):
            problems[jobId] = reason
            return outages.fail(jobId, interval: Double(Self.pollInterval.components.seconds)) ? .gone : nil
        }
    }

    /// T3 may record a thread's Claude session only after the launch returned; the log and the project need it.
    private func fillThreadSessions() -> Bool {
        var changed = false
        for index in runs.indices where runs[index].isActive && runs[index].owner == .t3 && runs[index].sessionId == nil {
            guard let sessionId = try? T3SessionMap.sessionId(ofThread: runs[index].jobId) else { continue }
            runs[index].sessionId = sessionId
            if let projectId = runs[index].projectId { projects.addSession(sessionId, to: projectId) }
            changed = true
        }
        return changed
    }

    nonisolated static func phase(for state: BackgroundState, startedAt: Date, now: Date = .now) -> QuickActionRun.Phase {
        switch state {
        case .working: .working
        case .blocked: .blocked
        case .idle: now.timeIntervalSince(startedAt) < startupGrace ? .working : .finished
        case .gone: .ended
        }
    }

    private func notify(_ run: QuickActionRun) {
        guard run.phase != .working else { return }
        Notifier.post(title: run.statusTitle, body: run.title, url: run.url, kind: .quickActionFinished)
    }

    private func save() {
        QuickActionRuns.save(runs, in: db)
    }
}

extension AppStore {
    /// The PR or trial behind a review target, from what LGTM already loaded.
    func quickActionSubject(for target: ReviewTarget) -> QuickActionSubject? {
        switch target {
        case .trial(let id):
            return localTrials.first { $0.id == id }.map(QuickActionSubject.trial)
        case .pullRequest:
            return listedPR(target).map(QuickActionSubject.pullRequest)
        }
    }
}

/// The `quick_action_runs` table, oldest first.
enum QuickActionRuns {
    static func load(in db: Database = .shared) -> [QuickActionRun] {
        ((try? db.query("SELECT * FROM quick_action_runs ORDER BY rowid")) ?? []).compactMap(run)
    }

    static func save(_ runs: [QuickActionRun], in db: Database = .shared) {
        do {
            try db.transaction {
                try db.execute("DELETE FROM quick_action_runs")
                for run in runs {
                    try db.execute(
                        """
                        INSERT OR REPLACE INTO quick_action_runs (job_id, session_id, action, target, title, url, directory,
                            session_directory, project_id, started_at, phase, finished_at, dismissed, agent_app)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        run.jobId, run.sessionId, run.action.rawValue, try StateCoding.json(run.target), run.title,
                        run.url?.absoluteString, run.directory, run.sessionDirectory, run.projectId, run.startedAt,
                        run.phase.rawValue, run.finishedAt, run.dismissed, run.app?.rawValue)
                }
            }
        } catch {
            NSLog("LGTM: couldn't save the quick action runs: \(error)")
        }
    }

    private static func run(_ row: Row) -> QuickActionRun? {
        guard let jobId = row.string("job_id"), let action = row.string("action").flatMap(QuickAction.init(rawValue:)),
              let target = row.json(ReviewTarget.self, "target"), let phase = row.string("phase").flatMap(QuickActionRun.Phase.init(rawValue:))
        else { return nil }
        return QuickActionRun(
            jobId: jobId, sessionId: row.string("session_id"), action: action, target: target, title: row.string("title") ?? "",
            url: row.string("url").flatMap(URL.init(string:)), directory: row.string("directory") ?? "",
            sessionDirectory: row.string("session_directory"), projectId: row.string("project_id"),
            startedAt: row.date("started_at") ?? .distantPast, phase: phase, finishedAt: row.date("finished_at"),
            dismissed: row.bool("dismissed"), app: row.string("agent_app").flatMap(AgentApp.init(rawValue:)))
    }
}
