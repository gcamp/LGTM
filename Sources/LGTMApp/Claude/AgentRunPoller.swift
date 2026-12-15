import Foundation
import Observation

/// Polls `claude agents --json --all`, and `t3 thread show` for T3 threads, for its owner's agent jobs.
@MainActor
@Observable
final class AgentRunPoller {
    static let interval: Duration = .seconds(4)
    /// A job can read idle for a moment before it picks up the message it was just given.
    nonisolated static let startupGrace: TimeInterval = 10

    /// What one poll read, before it is settled into states.
    struct Reading {
        var entries: [AgentEntry]
        var threads: [String: T3ThreadPoll]
    }

    /// Why T3 couldn't be asked about a thread, by job id; kept after the job is given up as gone.
    private(set) var problems: [String: String] = [:]
    @ObservationIgnored private var outages = T3Outages()
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Calls `poll` every interval until it returns false; does nothing while already polling.
    func start(_ poll: @escaping @MainActor () async -> Bool) {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.interval)
                guard await poll() else {
                    self?.task = nil
                    return
                }
            }
        }
    }

    /// The agent list if any job is Claude's, and each T3 thread that isn't backing off.
    func read(_ jobs: [String: AgentApp]) async -> Reading {
        let entries = jobs.values.contains(.claude) ? await BackgroundSessions.agents() : []
        var threads: [String: T3ThreadPoll] = [:]
        for (jobId, app) in jobs where app == .t3 && outages.shouldPoll(jobId) {
            threads[jobId] = await T3Threads.state(of: jobId)
        }
        return Reading(entries: entries, threads: threads)
    }

    /// The job's state from `reading`, or nil when there is nothing new; after a minute of T3 unreachable, `.gone`.
    func settle(_ jobId: String, app: AgentApp, in reading: Reading) -> BackgroundState? {
        switch (app, reading.threads[jobId]) {
        case (.claude, _):
            return reading.entries.first { $0.id == jobId }?.backgroundState ?? .gone
        case (.t3, .state(let state)?):
            outages.succeed(jobId)
            problems[jobId] = nil
            return state
        case (.t3, .unreachable(let reason)?):
            problems[jobId] = reason
            return outages.fail(jobId, interval: Double(Self.interval.components.seconds)) ? .gone : nil
        case (.t3, nil):
            return nil
        }
    }

    func clearProblem(_ jobId: String) {
        problems[jobId] = nil
    }

    /// `state`, but a job idle within its startup grace still reads as working.
    nonisolated static func graced(_ state: BackgroundState, since: Date, now: Date = .now) -> BackgroundState {
        state == .idle && now.timeIntervalSince(since) < startupGrace ? .working : state
    }
}
