import Foundation
import Observation

/// What the user can do with a review, done one way whoever asks: the window, the menus, the phone or the CLI.
@MainActor
@Observable
final class ReviewActions {
    /// Reviews queued to publish or publishing, so a second request can't publish them twice.
    private(set) var publishing: Set<ReviewTarget> = []
    @ObservationIgnored let hub: ReviewHub
    @ObservationIgnored let quickActions: QuickActionRunner
    @ObservationIgnored private let refresh: @MainActor () async -> Void
    var store: AppStore { hub.store }

    /// `refresh` reads the open PRs again, after a publish changed them.
    init(hub: ReviewHub, quickActions: QuickActionRunner, refresh: @escaping @MainActor () async -> Void) {
        self.hub = hub
        self.quickActions = quickActions
        self.refresh = refresh
    }

    // MARK: - Publishing

    /// What a publish opened, and why any item failed or only partly worked.
    struct PublishOutcome {
        var published: [RemotePR] = []
        var problems: [String] = []
        /// What stayed unpublished because Claude couldn't clean it up, and can go out as it is.
        var uncleaned: [ReviewTarget] = []
    }

    func isPublishing(anyOf targets: some Sequence<ReviewTarget>) -> Bool { !publishing.isDisjoint(with: targets) }

    /// Several selected reviews, in sidebar order, when every selected row is a trial or draft not already publishing.
    var publishableSelection: [ReviewTarget] {
        let targets = hub.navigation.selectedItems.compactMap(\.reviewTarget)
        guard targets.count > 1, targets.count == hub.navigation.selectedItems.count, targets.allSatisfy(store.isPublishable),
              !isPublishing(anyOf: targets)
        else { return [] }
        return hub.navigation.inSidebarOrder(targets)
    }

    /// Publishes each in sidebar order, after the trial it is stacked on. Claude first cleans up what they all say, unless
    /// `asIs`; if it can't for one, none goes out. A review published alone keeps the selection as its PR.
    func publish(_ targets: [ReviewTarget], asIs: Bool = false) async -> PublishOutcome {
        let targets = basesFirst(hub.navigation.inSidebarOrder(targets.filter { !publishing.contains($0) }))
        guard !targets.isEmpty else { return PublishOutcome() }
        publishing.formUnion(targets)
        defer { publishing.subtract(targets) }
        var outcome = PublishOutcome()
        if !asIs {
            let failures = await cleanUp(targets)
            guard failures.isEmpty else {
                outcome.problems = failures
                outcome.uncleaned = targets
                return outcome
            }
        }
        for target in targets {
            let model = hub.model(for: target)
            guard let (url, warning) = await model.publish(asIs: asIs), let context = model.context else {
                if let failure = model.cleanupFailure {
                    outcome.uncleaned.append(target)
                    outcome.problems.append(problem(target, failure))
                } else {
                    outcome.problems.append(problem(target, model.errorMessage ?? "not published"))
                }
                model.cleanupFailure = nil
                model.errorMessage = nil
                continue
            }
            // Read now: the user may have moved on to another review while it was going out.
            let isShownAlone = targets.count == 1 && hub.navigation.selection == target
            if let pr = list(target, context: context, at: url) {
                outcome.published.append(pr)
                if isShownAlone { hub.navigation.selection = pr.target }
            }
            if let warning { outcome.problems.append(targets.count == 1 ? warning : problem(target, title: context.title, warning)) }
        }
        Task { await refresh() }
        return outcome
    }

    /// Publishes one review for someone without a window to show the outcome in: the phone or the CLI.
    func publishAlone(_ target: ReviewTarget, asIs: Bool) async -> PublishRequest.Outcome {
        guard !publishing.contains(target) else { return .failed("It's already publishing in LGTM.") }
        let outcome = await publish([target], asIs: asIs)
        let problems = outcome.problems.joined(separator: "\n\n")
        if let pr = outcome.published.first { return .published(url: pr.url, warning: problems.isEmpty ? nil : problems) }
        guard outcome.uncleaned.isEmpty else { return .failed("Claude couldn't clean it up, so nothing was published. \(problems)") }
        return .failed(problems.isEmpty ? "LGTM didn't get a PR back. Check GitHub before trying again." : problems)
    }

    /// Publishes the trials and drafts among `targets`, then starts a session that links every target's PR to the others.
    /// `asIs` skips Claude's cleanup of what they say, which publishes nothing when it fails. `goal` is their group's name.
    func smartPublish(
        _ targets: [ReviewTarget], goal: String? = nil, instructions: String, asIs: Bool = false
    ) async -> SmartActionResult {
        let unpublished = targets.filter(store.isPublishable)
        let open = targets.filter { !unpublished.contains($0) }.compactMap(store.listedPR)
        let outcome = await publish(unpublished, asIs: asIs)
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
            try await quickActions.link(prs, goal: goal, instructions: instructions)
        } catch {
            problems.append("Claude didn't start: \(error.userMessage)")
        }
        return SmartActionResult(problems: problems)
    }

    /// Discards a review and selects its neighbour. When it fails, the review's model says why.
    @discardableResult
    func discard(_ target: ReviewTarget, options: Publishing.DiscardOptions) async -> Bool {
        guard await hub.model(for: target).discard(options) else { return false }
        hub.finished(target)
        // Before the database reload, so the list the phone gets next doesn't bring it back.
        if case .trial(let id) = target { store.localTrials.removeAll { $0.id == id } }
        return true
    }

    /// Lists the PR a trial or draft became in its place, though search lags; nil when it can't be built.
    func list(_ target: ReviewTarget, context: ReviewContext, at url: URL) -> RemotePR? {
        hub.finished(target)
        let listed = PullRequestRef.parse(url.absoluteString).flatMap { store.listedPR(.pullRequest($0)) }
        guard let pr = RemotePR.published(at: url, context: context, listed: listed) else { return nil }
        if case .trial(let id) = target { store.publishedTrials[pr.target] = id }
        store.notePublished(pr)
        Task { await hub.refetchAfterPublish(pr.target) }
        return pr
    }

    private func problem(_ target: ReviewTarget, title: String? = nil, _ message: String) -> String {
        "\(title ?? store.sidebarItem(target)?.title ?? target.storageKey): \(message)"
    }

    private static let cleanupsAtOnce = 4

    /// A few at a time, each its own `claude`. Returns why any failed, and then keeps no cleanup.
    private func cleanUp(_ targets: [ReviewTarget]) async -> [String] {
        let names = await NamedBranch.load()
        let models = targets.map(hub.model(for:))
        await withTaskGroup(of: Void.self) { group in
            for (index, model) in models.enumerated() {
                if index >= Self.cleanupsAtOnce { await group.next() }
                group.addTask { _ = await model.cleanUp(names: names) }
            }
        }
        var failures: [String] = []
        for model in models {
            if let failure = model.cleanupFailure { failures.append(problem(model.target, failure)) }
            model.cleanupFailure = nil
        }
        if !failures.isEmpty { models.forEach { $0.dropCleanup() } }
        return failures
    }

    /// GitHub refuses a PR whose base branch isn't pushed yet, so a stack goes out from the bottom.
    func basesFirst(_ targets: [ReviewTarget]) -> [ReviewTarget] {
        var remaining = targets
        var result: [ReviewTarget] = []
        while !remaining.isEmpty {
            let next = remaining.firstIndex { target in !remaining.contains { isStacked(target, on: $0) } } ?? 0
            result.append(remaining.remove(at: next))
        }
        return result
    }

    private func isStacked(_ target: ReviewTarget, on base: ReviewTarget) -> Bool {
        guard target != base, case .trial(let id) = target, case .trial(let baseId) = base,
              let trial = store.trial(id), let below = store.trial(baseId) else { return false }
        return trial.repoPath == below.repoPath && Publishing.baseBranch(trial.baseRef) == below.branch
    }
}
