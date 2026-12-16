import AppKit
import SwiftUI

/// `merge:<pr>` prints the repo's merge settings, the blockers and the `gh` commands Merge and Merge When Ready would
/// run; `snapshot:merge:<pr>` renders the sheet, then after a dry-run merge; `recent-merges` lists the last two weeks'.
@MainActor
enum MergeDebug {
    static func run(_ command: String, app: DebugApp) async -> Bool {
        GitHubWrites.dryRun = true
        if command == "recent-merges" {
            await app.loadProjectState()
            for item in await RecentMerges.load() {
                let project = ProjectMembership.project(
                    forPullRequest: item.pr.id, creator: app.store.sessionIndex.creator(of: item.pr), in: app.store.projects)
                print("\(item.mergedAt.ISO8601Format()) \(item.pr.id) [\(project?.id ?? "-")] \(item.pr.title)")
            }
        } else if let prompt = prompt(in: command, after: "merge:") {
            await printMerge(prompt)
        } else if let prompt = prompt(in: command, after: "snapshot:merge:") {
            do {
                try await snapshot(prompt, app: app)
            } catch {
                print("error: \(error)")
            }
        } else {
            return false
        }
        return true
    }

    private static func prompt(in command: String, after prefix: String) -> MergePrompt? {
        guard case .pullRequest(let ref) = DebugCommands.target(in: command, after: prefix) else { return nil }
        return MergePrompt(repo: ref.repo, number: ref.number, title: "")
    }

    private static func printMerge(_ prompt: MergePrompt) async {
        let model = MergeModel(prompt: prompt)
        await model.load()
        guard let info = model.info else { return print("error: \(model.phase)") }
        let settings = info.settings
        print("allowed: \(settings.allowed.map(\.rawValue)) viewer default: \(settings.viewerDefault?.rawValue ?? "-") → \(model.method.rawValue)")
        print("auto-merge allowed: \(settings.autoMergeAllowed), viewer can enable: \(info.viewerCanEnableAutoMerge), on: \(info.autoMergeEnabled)")
        print("deletes branches on merge: \(settings.deleteBranchOnMerge), squash: \(settings.squashTitle ?? "-") / \(settings.squashMessage ?? "-")")
        let status = info.status
        print("state: \(status.mergeable) \(status.mergeStateStatus ?? "-") review: \(status.reviewDecision ?? "-") approvals: \(status.approvals)")
        let assessment = info.assessment
        print("can merge now: \(assessment.canMergeNow), offers auto-merge: \(info.offersAutoMerge)")
        for blocker in assessment.blockers {
            print("  [\(blocker.blocking ? "blocking" : "warning")\(blocker.autoMergeWaits ? ", auto waits" : "")] \(blocker.message)")
        }
        print("cleanup: \(model.cleanups.isEmpty ? "-" : model.cleanups.map { "\($0.worktree) (\($0.branch))" }.joined(separator: ", "))")
        if info.mergesStack, let stack = info.stack {
            let numbers = info.stackBelow.map { "#\($0.number)" }.joined(separator: ", ")
            print("stack #\(stack.number): merges \(numbers) below it into \(info.mergeBase), all or none")
            let request = StackMergeRequest(repo: info.repo, number: info.number, method: model.method)
            return print("merge would run: \(Shell.displayLine(request.arguments)), polling its merge-async result")
        }
        if let request = model.request(auto: false) { print("merge would run: \(request.display)") }
        if let request = model.request(auto: true) { print("merge when ready would run: \(request.display)") }
    }

    private static func snapshot(_ prompt: MergePrompt, app: DebugApp) async throws {
        let model = MergeModel(prompt: prompt)
        await model.load()
        guard model.info != nil else { return print("error: \(model.phase)") }
        let name = "merge-\(GitHubRepo.shortName(prompt.repo))-\(prompt.number)"
        let sheet = MergeSheet(model: model).environment(app.store).environment(app.poller)
        let window = DebugSnapshot.window(sheet, size: NSSize(width: 560, height: 560))
        try await DebugSnapshot.capture(window, name: name)
        if model.canMerge {
            await model.merge(auto: false, store: app.store, poller: app.poller)
            try await DebugSnapshot.capture(window, name: "\(name)-done")
        } else if model.canAutoMerge {
            await model.merge(auto: true, store: app.store, poller: app.poller)
            try await DebugSnapshot.capture(window, name: "\(name)-auto")
        }
        window.orderOut(nil)
    }
}
