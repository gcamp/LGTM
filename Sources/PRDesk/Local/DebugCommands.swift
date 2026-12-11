import Foundation

/// `PRDESK_DEBUG=review:trial:<id>` or `review:pr:<owner/name>#<n>` prints the diff summary and formatted review;
/// `PRDESK_DEBUG=watch` prints the live trial list for PRDESK_DEBUG_SECONDS (default 20). Both exit afterwards.
@MainActor
enum DebugCommands {
    static func runIfRequested(store: AppStore, trialStore: TrialStore) {
        guard let command = ProcessInfo.processInfo.environment["PRDESK_DEBUG"] else { return }
        Task {
            if command == "watch" {
                await watch(store: store, trialStore: trialStore)
            } else if command.hasPrefix("review:"), let target = parseTarget(String(command.dropFirst("review:".count))) {
                await printReview(for: target)
            } else {
                print("Unknown PRDESK_DEBUG command: \(command)")
            }
            exit(0)
        }
    }

    private static func parseTarget(_ string: String) -> ReviewTarget? {
        if string.hasPrefix("trial:") { return .trial(String(string.dropFirst("trial:".count))) }
        guard string.hasPrefix("pr:") else { return nil }
        let parts = string.dropFirst("pr:".count).split(separator: "#")
        guard parts.count == 2, let number = Int(parts[1]) else { return nil }
        return .pullRequest(repo: String(parts[0]), number: number)
    }

    private static func printReview(for target: ReviewTarget) async {
        do {
            let context = try await ReviewContext.resolve(target)
            print("title: \(context.title)\nbranch: \(context.branch) base: \(context.baseRef)")
            print("repo: \(context.repoPath ?? "-") workdir: \(context.workingDirectory ?? "-") session: \(context.sessionId ?? "-")")
            for mode in [DiffMode.full, .sinceLastReview] {
                let diff = try await DiffLoader.load(context, mode: mode)
                let files = diff.patch.components(separatedBy: "\ndiff --git ").count - (diff.patch.isEmpty ? 1 : 0)
                print("[\(mode.rawValue)] -> \(diff.mode.rawValue): \(diff.source), \(files) files, \(diff.patch.utf8.count) bytes, since-last-review available: \(diff.canShowSinceLastReview)")
            }
            let draft = ReviewDraft.load(for: target)
            print("----- formatted review -----")
            print(ReviewFormatter.message(for: context, overall: draft.overallComment, comments: draft.comments))
        } catch {
            print("error: \(error)")
        }
    }

    private static func watch(store: AppStore, trialStore: TrialStore) async {
        let seconds = Double(ProcessInfo.processInfo.environment["PRDESK_DEBUG_SECONDS"] ?? "") ?? 20
        trialStore.start()
        var last: [LocalTrial]?
        let deadline = Date.now.addingTimeInterval(seconds)
        while Date.now < deadline {
            if store.localTrials != last {
                last = store.localTrials
                print("trials: \(store.localTrials.map { "\($0.id) “\($0.title)”" })")
                fflush(stdout)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
