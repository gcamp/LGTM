import Foundation
import LGTMSync
import Observation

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
struct QuickActionRun: AgentOwned, Codable, Hashable, Identifiable, Sendable {
    enum Phase: String, Codable, Sendable { case working, blocked, finished, ended }

    var id: String { jobId }
    var jobId: String
    var sessionId: String?
    var action: QuickAction
    /// Nil for a project's thread, which works on no review.
    var target: ReviewTarget?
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
    /// The other reviews it works on, for a Smart Deploy.
    var alsoTargets: [ReviewTarget]? = nil

    func covers(_ review: ReviewTarget) -> Bool { target == review || alsoTargets?.contains(review) == true }

    var isActive: Bool { phase == .working || phase == .blocked }

    /// Its thread, for the phone to open; nil for a Claude run.
    func phoneThread(environmentId: String? = T3Home.environmentId()) -> RemoteIndex.ActionThread? {
        guard owner == .t3, let thread = T3Threads.thread(jobId, environmentId: environmentId) else { return nil }
        return RemoteIndex.ActionThread(action: action.title, thread: thread)
    }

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
    static let keptRuns = 200

    private(set) var runs: [QuickActionRun]
    private(set) var launches: [ReviewTarget: QuickActionLaunch] = [:]
    /// Why T3 couldn't be asked about a run's thread, by job id; kept after the run is given up as ended.
    var problems: [String: String] { poller.problems }
    @ObservationIgnored private let poller = AgentRunPoller()
    @ObservationIgnored private let projects: any ProjectLookup
    @ObservationIgnored private let db: Database
    /// Model override for debug runs, e.g. "haiku".
    @ObservationIgnored var model: String?
    /// App override for debug runs; the setting otherwise.
    @ObservationIgnored var agentApp: AgentApp?

    init(projects: any ProjectLookup, db: Database = .shared) {
        self.projects = projects
        self.db = db
        runs = QuickActionRuns.load(in: db)
    }

    /// The newest run on `target` the user hasn't dismissed.
    func latestRun(for target: ReviewTarget) -> QuickActionRun? {
        runs.last { $0.covers(target) && $0.dismissed != true }
    }

    func activeRun(for target: ReviewTarget) -> QuickActionRun? {
        runs.last { $0.covers(target) && $0.isActive }
    }

    func project(for subject: QuickActionSubject) -> Project? {
        switch subject {
        case .pullRequest(let pr): projects.project(forPullRequest: pr.id)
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
        poller.clearProblem(run.jobId)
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
        let directory = try await Worktrees.resolveDirectory(branch: subject.branch, clone: clone, pushesToOrigin: pushesToOrigin)
        var problem: String?
        if !pushesToOrigin, case .existing(let path, _) = directory, !(await Worktrees.isClean(path, untracked: false)) {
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
        let directory = try await Worktrees.materialize(plan.directory, clone: plan.clone)
        let name = "\(plan.action.title): \(plan.subject.title)"
        let started = try await (agentApp ?? AgentApp.preferred).start(
            message: prompt, worktree: directory, branch: plan.directory.branch, clone: plan.clone, name: name, model: model)
        let project = project(for: plan.subject)
        if let project, let sessionId = started.sessionId {
            projects.addSession(sessionId, to: project.id)
        }
        let run = QuickActionRun(
            jobId: started.jobId, sessionId: started.sessionId, action: plan.action, target: target, title: plan.subject.title,
            url: plan.subject.url, directory: directory, sessionDirectory: started.directory, projectId: project?.id,
            startedAt: .now, phase: .working, app: started.app)
        launches[target] = nil
        record(run)
        return run
    }

    /// Publishes the trials and drafts among `targets`, then starts a session that links every target's PR to the others.
    /// `asIs` skips Claude's cleanup of what they say, which publishes nothing when it fails. `goal` is their group's name.
    func smartPublish(
        _ targets: [ReviewTarget], goal: String? = nil, instructions: String, asIs: Bool = false, hub: ReviewHub
    ) async -> SmartActionResult {
        let unpublished = targets.filter(hub.store.isPublishable)
        let open = targets.filter { !unpublished.contains($0) }.compactMap(hub.store.listedPR)
        let outcome = await hub.publish(unpublished, asIs: asIs)
        guard outcome.uncleaned.isEmpty else {
            let lead = outcome.published.isEmpty ? "Claude couldn't clean this up, so nothing was published." : "Claude couldn't clean up everything."
            return SmartActionResult(problems: [lead] + outcome.problems, canRunAsIs: true)
        }
        let prs = outcome.published + open
        var problems = outcome.problems
        guard prs.count > 1 else {
            problems.append("Claude didn't start: fewer than two PRs are published, so there is nothing to link.")
            return SmartActionResult(problems: problems)
        }
        do {
            // Claude edits the PRs through `gh` and leaves the checkout alone, so any repo's clone does.
            let clone = try await Self.clone(ofAny: prs)
            let owner = prs.first { activeRun(for: $0.target) == nil } ?? prs[0]
            let prompt = SmartPublishPrompt(pullRequests: prs, goal: goal).text(instructions: instructions)
            try await start(.smartPublish, prompt: prompt, on: prs, owner: owner, goal: goal, clone: clone)
        } catch {
            problems.append("Claude didn't start: \(error.userMessage)")
        }
        return SmartActionResult(problems: problems)
    }

    /// The PRs among `targets` that can go out now: approved, checks passed, no conflicts, and no run on them already.
    func deployable(_ targets: [ReviewTarget], in store: AppStore) -> [RemotePR] {
        targets.compactMap(store.listedPR).filter { $0.isReadyToDeploy && !isBusy($0.target) }
    }

    /// Starts one session that deploys the ready PRs among `targets` in the order they need, and says which it left out;
    /// returns what went wrong. `goal` is their group's name.
    func smartDeploy(_ targets: [ReviewTarget], goal: String? = nil, instructions: String, store: AppStore) async -> [String] {
        let prs = deployable(targets, in: store)
        guard prs.count > 1 else { return ["Claude didn't start: fewer than two of the PRs are ready to deploy."] }
        let ready = Set(prs.map(\.target))
        let leftOut = targets.filter { !ready.contains($0) }.compactMap(store.sidebarItem)
        // Holds every PR until the run is recorded, so none can be deployed twice.
        for target in ready { launches[target] = QuickActionLaunch(action: .smartDeploy) }
        defer { for target in ready { launches[target] = nil } }
        do {
            let clones = try await Self.clones(of: prs)
            let homes = Set(prs.map { projects.project(forPullRequest: $0.id)?.id })
            let project = homes.count == 1 ? projects.project(forPullRequest: prs[0].id).map(brief(of:)) : nil
            let prompt = SmartDeployPrompt(pullRequests: prs, clones: clones, leftOut: leftOut, goal: goal, project: project)
            try await start(
                .smartDeploy, prompt: prompt.text(instructions: instructions), on: prs, owner: prs[0], goal: goal,
                clone: clones[prs[0].repo] ?? "", covering: prs.dropFirst().map(\.target))
            return []
        } catch {
            return ["Claude didn't start: \(error.userMessage)"]
        }
    }

    /// Starts and records a session on several PRs, in `clone`; the run shows on `owner` and the PRs it is `covering`.
    private func start(
        _ action: QuickAction, prompt: String, on prs: [RemotePR], owner: RemotePR, goal: String?, clone: String,
        covering others: [ReviewTarget]? = nil
    ) async throws {
        let title = goal ?? prs.map(\.title).joined(separator: " · ")
        let started = try await (agentApp ?? AgentApp.preferred).start(
            message: prompt, worktree: clone, branch: owner.headRef, clone: clone, name: "\(action.title): \(title)", model: model)
        let project = projects.project(forPullRequest: owner.id)
        if let project, let sessionId = started.sessionId {
            projects.addSession(sessionId, to: project.id)
        }
        let run = QuickActionRun(
            jobId: started.jobId, sessionId: started.sessionId, action: action, target: owner.target, title: title,
            url: owner.url, directory: clone, sessionDirectory: started.directory, projectId: project?.id, startedAt: .now,
            phase: .working, app: started.app, alsoTargets: others)
        record(run)
    }

    /// Starts a thread on the project itself, in the repo's main checkout; several can run at once.
    @discardableResult
    func startThread(in group: ProjectGroup, at checkout: Checkout, instructions: String) async throws -> QuickActionRun {
        let project = group.project
        let branch = GitHubRemote.defaultBranch(ofCheckout: checkout.path)
        let prompt = ProjectThreadPrompt(project: brief(of: project), checkout: checkout, defaultBranch: branch, items: group.items)
        let title = ProjectThreadPrompt.title(project: project.name, instructions: instructions)
        let started = try await (agentApp ?? AgentApp.preferred).start(
            message: prompt.text(instructions: instructions), worktree: checkout.path, branch: branch ?? "", clone: checkout.path,
            name: title, model: model)
        if let sessionId = started.sessionId { projects.addSession(sessionId, to: project.id) }
        let run = QuickActionRun(
            jobId: started.jobId, sessionId: started.sessionId, action: .newThread, target: nil, title: title, url: nil,
            directory: checkout.path, sessionDirectory: started.directory, projectId: project.id, startedAt: .now,
            phase: .working, app: started.app)
        record(run)
        return run
    }

    private func record(_ run: QuickActionRun) {
        runs = Array((runs + [run]).suffix(Self.keptRuns))
        save()
        startPolling()
    }

    /// Each repo's clone; deploying reads all of them, so one missing stops it.
    @concurrent private static func clones(of prs: [RemotePR]) async throws -> [String: String] {
        var clones: [String: String] = [:]
        for repo in Set(prs.map(\.repo)).sorted() {
            guard let found = RepoLocator.clone(of: repo) else { throw QuickActionError.noClone(repo) }
            clones[repo] = FilePaths.canonical(found)
        }
        return clones
    }

    @concurrent private static func clone(ofAny prs: [RemotePR]) async throws -> String {
        for repo in prs.map(\.repo) {
            if let found = RepoLocator.clone(of: repo) { return FilePaths.canonical(found) }
        }
        throw QuickActionError.noClone(prs.map(\.repo).joined(separator: " or "))
    }

    private func brief(of project: Project) -> ProjectBrief {
        let url = projects.notesURL(for: project.id)
        let notes = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return ProjectBrief(id: project.id, name: project.name, notesPath: url.path, notes: notes)
    }

    // MARK: - Tracking

    private func startPolling() {
        poller.start { [weak self] in await self?.poll() ?? false }
    }

    /// Updates every active run; returns false, ending the loop, once none is left.
    private func poll() async -> Bool {
        let active = runs.filter(\.isActive)
        let reading = await poller.read(Dictionary(active.map { ($0.jobId, $0.owner) }) { first, _ in first })
        var states: [String: BackgroundState] = [:]
        for run in active {
            states[run.jobId] = poller.settle(run.jobId, app: run.owner, in: reading)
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
        return runs.contains(where: \.isActive)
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
        switch AgentRunPoller.graced(state, since: startedAt, now: now) {
        case .working: .working
        case .blocked: .blocked
        case .idle: .finished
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

/// What came of a smart action.
struct SmartActionResult {
    var problems: [String] = []
    /// Only Claude's cleanup stopped it.
    var canRunAsIs = false
}

extension AppStore {
    /// The PR or trial behind a review target, from what LGTM already loaded.
    func quickActionSubject(for target: ReviewTarget) -> QuickActionSubject? {
        switch target {
        case .trial(let id):
            return trial(id).map(QuickActionSubject.trial)
        case .pullRequest:
            return listedPR(target).map(QuickActionSubject.pullRequest)
        }
    }
}
