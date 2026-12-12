import AppKit
import Foundation
import SwiftUI

/// PRDESK_DEBUG=merge:pr:<owner/name>#<n> prints the repo's merge settings, the blockers and the `gh` commands Merge and
/// Merge When Ready would run, without running them. snapshot:merge:pr:<owner/name>#<n> renders the merge sheet, then
/// after a dry-run merge, to /tmp/prdesk-snapshot-merge-<name>-<n>-*.png. recent-merges prints the PRs merged in the last
/// two weeks and the project each one's page lists it under.
@MainActor
enum MergeDebugCommands {
    static func run(
        _ command: String, store: AppStore, poller: PRPoller, projects: ProjectStore, inbox: InboxPoller
    ) async -> Bool {
        MergeModel.dryRun = true
        if command == "recent-merges" {
            await DebugCommands.loadProjectState(store: store, projects: projects, inbox: inbox)
            for item in await RecentMerges.load() {
                let project = ProjectMembership.project(
                    forPullRequest: item.pr.draftKey, creator: store.sessionIndex.creator(of: item.pr), in: store.projects)
                print("\(item.mergedAt.ISO8601Format()) \(item.pr.id) [\(project?.id ?? "-")] \(item.pr.title)")
            }
            return true
        }
        if command.hasPrefix("merge:"), let prompt = prompt(String(command.dropFirst("merge:".count))) {
            await printMerge(prompt)
            return true
        }
        let prefix = "snapshot:merge:"
        guard command.hasPrefix(prefix), let prompt = prompt(String(command.dropFirst(prefix.count))) else { return false }
        do {
            try await snapshot(prompt, store: store, poller: poller)
        } catch {
            print("error: \(error)")
        }
        return true
    }

    private static func prompt(_ string: String) -> MergePrompt? {
        guard case .pullRequest(let repo, let number) = DebugCommands.parseTarget(string) else { return nil }
        return MergePrompt(repo: repo, number: number, title: "")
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
        print("cleanup: \(model.cleanup.map { "\($0.worktree) (\($0.branch))" } ?? "-")")
        if let request = model.request(auto: false) { print("merge would run: \(request.display)") }
        if let request = model.request(auto: true) { print("merge when ready would run: \(request.display)") }
    }

    private static func snapshot(_ prompt: MergePrompt, store: AppStore, poller: PRPoller) async throws {
        let model = MergeModel(prompt: prompt)
        await model.load()
        guard model.info != nil else { return print("error: \(model.phase)") }
        let name = "merge-\(prompt.repo.split(separator: "/").last ?? "")-\(prompt.number)"
        let sheet = MergeSheet(model: model).environment(store).environment(poller)
        let window = DebugCommands.offscreenWindow(sheet, size: NSSize(width: 560, height: 560))
        try await capture(window, name: name)
        if model.canMerge {
            await model.merge(auto: false, store: store, poller: poller)
            try await capture(window, name: "\(name)-done")
        } else if model.canAutoMerge {
            await model.merge(auto: true, store: store, poller: poller)
            try await capture(window, name: "\(name)-auto")
        }
        window.orderOut(nil)
    }

    private static func capture(_ window: NSWindow, name: String) async throws {
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(800))
            try await DebugCommands.bitmap(of: window, webView: nil)?.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: "/tmp/prdesk-snapshot-\(name)-\(appearanceName).png"))
        }
        print("wrote /tmp/prdesk-snapshot-\(name)-{light,dark}.png")
    }
}
