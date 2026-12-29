import Foundation

/// Runs what `lgtm trial publish` asks for, one at a time so a stack's trials go out in the order they were asked.
@MainActor
final class PublishRequestRunner {
    private let db: Database
    private let publish: @MainActor (PublishRequest) async -> PublishRequest.Outcome
    private var queue: [PublishRequest] = []
    private var isRunning = false
    private var listener: ChangeListener?

    init(db: Database = .shared, publish: @escaping @MainActor (PublishRequest) async -> PublishRequest.Outcome) {
        self.db = db
        self.publish = publish
    }

    func start(name: String = Database.changeNotification) {
        guard listener == nil else { return }
        do { try PublishRequests.recover(in: db) } catch { NSLog("LGTM: couldn't recover publish requests: \(error)") }
        listener = ChangeListener(name: name) { [weak self] in
            MainActor.assumeIsolated { self?.takeWaiting() }
        }
        takeWaiting()
    }

    private func takeWaiting() {
        do { queue += try PublishRequests.take(in: db) } catch { NSLog("LGTM: couldn't read publish requests: \(error)") }
        guard !isRunning, !queue.isEmpty else { return }
        isRunning = true
        Task {
            while !queue.isEmpty {
                let request = queue.removeFirst()
                let outcome = await publish(request)
                do { try PublishRequests.finish(request.id, outcome, in: db) } catch { NSLog("LGTM: couldn't record a publish: \(error)") }
            }
            isRunning = false
        }
    }
}

extension ReviewHub {
    /// What the Publish button does, except that it won't drop review comments the user hasn't sent.
    func publish(_ request: PublishRequest) async -> PublishRequest.Outcome {
        let target = ReviewTarget.trial(request.trial)
        guard TrialStore.record(request.trial) != nil else { return .failed(TrialError.notFound(request.trial).description) }
        guard !publishing.contains(target), !model(for: target).isPublishing else { return .failed("It's already publishing in LGTM.") }
        let draft = ReviewDraft.load(for: target)
        guard draft.pendingCount == 0, !draft.hasPendingOverall else {
            return .failed("The user has review comments on it they haven't sent, which publishing would discard. Ask them first.")
        }
        let outcome = await publish([target], asIs: request.asIs)
        let problems = outcome.problems.joined(separator: "\n\n")
        if let pr = outcome.published.first { return .published(url: pr.url, warning: problems.isEmpty ? nil : problems) }
        guard outcome.uncleaned.isEmpty else { return .failed("Claude couldn't clean it up, so nothing was published. \(problems)") }
        return .failed(problems.isEmpty ? "LGTM didn't get a PR back. Check GitHub before trying again." : problems)
    }
}
