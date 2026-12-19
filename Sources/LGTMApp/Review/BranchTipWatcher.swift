import Foundation
import Observation

/// After a review is sent, polls the branch tip so the window can reload and the user hears when Claude replied.
@MainActor
@Observable
final class BranchTipWatcher {
    static let pollInterval: Duration = .seconds(15)
    static let watchAfterSend: TimeInterval = 30 * 60

    /// Latest tip seen per watched target; review windows reload when theirs changes.
    private(set) var tips: [ReviewTarget: String] = [:]

    private struct Watch {
        var context: ReviewContext
        var tip: String
        var sentAt: Date
        var notified = false
    }

    @ObservationIgnored private var watches: [ReviewTarget: Watch] = [:]
    @ObservationIgnored private var openWindows: [ReviewTarget: Int] = [:]
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    func reviewSent(_ context: ReviewContext, tip: String) {
        watches[context.target] = Watch(context: context, tip: tip, sentAt: .now)
        tips[context.target] = tip
        startPolling()
    }

    func windowOpened(_ target: ReviewTarget) {
        openWindows[target, default: 0] += 1
    }

    func windowClosed(_ target: ReviewTarget) {
        let count = (openWindows[target] ?? 1) - 1
        openWindows[target] = count > 0 ? count : nil
    }

    private func isActive(_ target: ReviewTarget, _ watch: Watch) -> Bool {
        openWindows[target] != nil || Date.now.timeIntervalSince(watch.sentAt) < Self.watchAfterSend
    }

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard let self, await self.poll() else { return }
            }
        }
    }

    /// Checks every active watch once; returns false and stops when none is left.
    private func poll() async -> Bool {
        watches = watches.filter { isActive($0.key, $0.value) }
        guard !watches.isEmpty else {
            pollTask = nil
            return false
        }
        for (target, watch) in watches {
            guard let tip = await DiffLoader.currentTip(of: watch.context), tip != watch.tip, watches[target] != nil else { continue }
            watches[target]?.tip = tip
            tips[target] = tip
            // One notification per sent review, however many commits the reply takes.
            if watches[target]?.notified == false {
                watches[target]?.notified = true
                Notifier.post(
                    title: "Claude pushed new commits on \(watch.context.branch)", body: watch.context.title,
                    url: watch.context.pullRequest?.url, kind: .claudeReplied)
                let label = watch.context.pullRequest.map { PullRequestRef(repo: $0.repo, number: $0.number).label } ?? watch.context.branch
                PhoneAlerts.post(.claudePushed(on: label, review: target.storageKey))
            }
        }
        return true
    }
}
