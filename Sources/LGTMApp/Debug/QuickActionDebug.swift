import Foundation

/// `quick-action:<action>:<target>` prints the plan and prompt without starting anything. `quick-action-e2e:<repo>:<branch>`
/// really starts a custom action on a throwaway lgtm-* repo, with runs kept in /tmp/lgtm-e2e, and waits for it to finish;
/// LGTM_DEBUG_AGENT_APP picks Claude or T3 Code for it.
@MainActor
enum QuickActionDebug {
    static let e2eRoot = URL(fileURLWithPath: "/tmp/lgtm-e2e")

    static func run(_ command: String, app: DebugApp) async -> Bool {
        let projects = app.projects
        if command.hasPrefix("quick-action-e2e:") {
            await endToEnd(String(command.dropFirst("quick-action-e2e:".count)), projects: projects)
            return true
        }
        guard command.hasPrefix("quick-action:") else { return false }
        let parts = command.dropFirst("quick-action:".count).split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, let action = QuickAction(rawValue: parts[0]), let target = DebugCommands.parseTarget(parts[1]) else {
            print("usage: LGTM_DEBUG=quick-action:<\(QuickAction.allCases.map(\.rawValue).joined(separator: "|"))>:<target>")
            return true
        }
        projects.reload()
        await printPlan(action, target: target, runner: QuickActionRunner(projects: projects))
        return true
    }

    private static func printPlan(_ action: QuickAction, target: ReviewTarget, runner: QuickActionRunner) async {
        do {
            let subject = try await subject(for: target)
            let inProject = runner.project(for: subject) != nil
            print("available: \(QuickAction.allCases.filter { $0.isAvailable(for: subject, inProject: inProject) }.map(\.rawValue))")
            let plan = try await runner.prepare(action, on: subject)
            print("clone: \(plan.clone)\ndirectory: \(plan.directory)\nproblem: \(plan.problem ?? "-")")
            print("branch: \(plan.directory.branch)\npush: \(plan.prompt.pushCommand ?? "-")")
            print("----- prompt -----")
            print(plan.prompt.text(instructions: DebugEnvironment.prompt ?? ""))
        } catch {
            print("error: \(error.userMessage)")
        }
    }

    private static func subject(for target: ReviewTarget) async throws -> QuickActionSubject {
        switch target {
        case .trial(let id):
            guard let trial = TrialStore.record(id) else { throw ReviewError.missingTrial(id) }
            return .trial(trial)
        case .pullRequest(let repo, let number):
            let prs = try await GitHubClient.fetchOpenPRs()
            guard let pr = prs.first(where: { $0.repo.lowercased() == repo.lowercased() && $0.number == number }) else {
                throw GitHubError.graphQL("\(repo)#\(number) is not one of your open PRs")
            }
            return .pullRequest(pr)
        }
    }

    /// `projects` is never loaded here, so the throwaway trial joins no project and none is written.
    private static func endToEnd(_ argument: String, projects: ProjectStore) async {
        let parts = argument.split(separator: ":", maxSplits: 1).map(String.init)
        // `claude --bg` starts in the repo itself, so it must be a folder Claude Code trusts.
        guard parts.count == 2, URL(fileURLWithPath: parts[0]).lastPathComponent.hasPrefix("lgtm-") else {
            return print("usage: LGTM_DEBUG=quick-action-e2e:<path ending in lgtm-…>:<branch>")
        }
        let trial = LocalTrial(
            id: "e2e", repoPath: parts[0], worktreePath: parts[0], branch: parts[1], baseRef: "main", title: "E2E quick action",
            body: "", createdAt: .now)
        try? FileManager.default.createDirectory(at: e2eRoot, withIntermediateDirectories: true)
        guard let db = try? Database(path: e2eRoot.appendingPathComponent("runs.sqlite").path) else {
            return print("error: can't open \(e2eRoot.path)/runs.sqlite")
        }
        let runner = QuickActionRunner(projects: projects, db: db)
        runner.model = DebugEnvironment.model ?? "haiku"
        runner.agentApp = DebugEnvironment.agentApp
        do {
            let plan = try await runner.prepare(.custom, on: .trial(trial))
            print("directory: \(plan.directory) project: \(plan.prompt.project?.id ?? "-") problem: \(plan.problem ?? "-")")
            let prompt = plan.prompt.text(instructions: DebugEnvironment.prompt ?? "Reply with one word.")
            let run = try await runner.start(plan, prompt: prompt)
            print("started \(run.owner.rawValue) job \(run.jobId) session \(run.sessionId ?? "-") at \(run.sessionDirectory ?? "-") for \(run.directory)")
            fflush(stdout)
            var phase = run.phase
            let deadline = Date.now.addingTimeInterval(DebugEnvironment.wait ?? 300)
            while Date.now < deadline {
                try await Task.sleep(for: .seconds(1))
                guard let current = runner.runs.last(where: { $0.jobId == run.jobId }) else { break }
                if current.phase != phase {
                    phase = current.phase
                    print("phase: \(phase.rawValue) active run on target: \(runner.activeRun(for: .trial("e2e"))?.jobId ?? "-")")
                    fflush(stdout)
                }
                if !current.isActive { break }
            }
            print("final: \(String(describing: runner.runs.last))")
        } catch {
            print("error: \(error.userMessage)")
        }
    }
}
