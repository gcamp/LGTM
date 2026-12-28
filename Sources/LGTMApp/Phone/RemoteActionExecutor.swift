import Foundation

/// What runs phone actions for real; the app's is `AppActionPerformer`, tests stand in their own.
@MainActor
protocol RemoteActionPerforming {
    /// The branch's head as GitHub (or the trial's checkout) has it now; nil when it can't be told.
    func currentHead(of target: RemoteTarget) async -> String?
    func perform(_ action: RemoteAction) async -> RemoteActionResult
}

/// Runs each phone action at most once, refusing a merge whose branch moved since the phone saw it.
@MainActor
final class RemoteActionExecutor {
    private let log: RemoteActionLog
    private let performer: any RemoteActionPerforming

    init(log: RemoteActionLog, performer: any RemoteActionPerforming) {
        self.log = log
        self.performer = performer
    }

    /// The result to post, and whether the action ran now: false for one seen before, which gets its first result again.
    func run(_ action: RemoteAction) async -> (result: RemoteActionResult, ranNow: Bool) {
        let claim: RemoteActionLog.Claim
        do {
            claim = try log.claim(action.id)
        } catch {
            // Without the record, running it could run it twice later.
            let message = "The Mac couldn't record it: \(error.userMessage)"
            return (RemoteActionResult(id: action.id, outcome: .failed, message: message), false)
        }
        if case .seen(let result) = claim {
            let stopped = RemoteActionResult(
                id: action.id, outcome: .failed, message: "The Mac stopped while running it; check before trying again.")
            return (result ?? stopped, false)
        }
        let result: RemoteActionResult
        if let refusal = await refusal(for: action) {
            result = RemoteActionResult(id: action.id, outcome: .refused, message: refusal)
        } else {
            result = await performer.perform(action)
        }
        // A sign-in link works once, so it isn't kept to answer a replay.
        var kept = result
        kept.link = nil
        try? log.finish(kept)
        return (result, true)
    }

    /// Why a merge, deploy or publish can't go ahead: the phone saw no head, or the branch moved since. Others run as asked.
    func refusal(for action: RemoteAction) async -> String? {
        let verb: String
        switch action.kind {
        case .smartPublish(let request): return await moved(request.publishing, verb: "published")
        case .smartDeploy(let request): return await moved(request.deploying, verb: "deployed")
        case .merge: verb = "merged"
        case .quickAction(let raw) where raw == QuickAction.deploy.rawValue: verb = "deployed"
        case .publish, .publishAsIs: verb = "published"
        default: return nil
        }
        guard let target = action.target else { return "It doesn't name a review, so it wasn't \(verb)." }
        if case .trial = target, verb != "published" { return "Only a pull request can be \(verb)." }
        return await moved(target, from: action.headSha, verb: verb)
    }

    /// Why one of several can't be acted on, which stops them all.
    private func moved(_ branches: [RemoteAction.SmartPublish.Branch], verb: String) async -> String? {
        for branch in branches {
            if let refusal = await moved(branch.target, from: branch.headSha, verb: verb) { return "\(branch.target.label): \(refusal)" }
        }
        return nil
    }

    /// Why the branch can't be acted on: its head isn't the one the phone saw, or nobody can tell.
    private func moved(_ target: RemoteTarget, from seen: String?, verb: String) async -> String? {
        guard let expected = seen else { return "The phone didn't know the branch's head, so it wasn't \(verb)." }
        guard let head = await performer.currentHead(of: target) else { return "GitHub didn't say where the branch is now." }
        return Self.moved(from: expected, to: head, verb: verb)
    }

    /// "The branch moved…" when `head` isn't `expected`.
    static func moved(from expected: String, to head: String, verb: String = "merged") -> String? {
        guard head.lowercased() != expected.lowercased() else { return nil }
        return "The branch moved since you looked (\(expected.prefix(7)) → \(head.prefix(7))), so it wasn't \(verb)."
    }
}
