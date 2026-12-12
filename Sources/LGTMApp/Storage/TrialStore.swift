import Foundation

/// Mirrors the `trials` table into AppStore.localTrials; reloaded when the database reports a change.
@MainActor
final class TrialStore {
    private let store: AppStore
    private var reloadTask: Task<Void, Never>?
    private var pruneTimer: Timer?

    init(store: AppStore) {
        self.store = store
    }

    func start() {
        guard pruneTimer == nil else { return }
        // Branches can disappear without touching the database, so re-check them periodically.
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleReload() }
        }
        scheduleReload()
    }

    func stop() {
        pruneTimer?.invalidate()
        pruneTimer = nil
    }

    func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let trials = await Self.loadLiveTrials()
            guard !Task.isCancelled, let self else { return }
            if self.store.localTrials != trials { self.store.localTrials = trials }
            self.store.pruneSnoozes(trials: trials)
        }
    }

    // MARK: - Records

    /// Reads every record, deletes those whose branch is gone, newest first.
    nonisolated static func loadLiveTrials() async -> [LocalTrial] {
        var live: [LocalTrial] = []
        for var trial in loadRecords() {
            if trial.draftPRNumber != nil, trial.draftPRRepo == nil {
                trial.draftPRRepo = RepoLocator.originSlug(ofCheckout: trial.repoPath)
            }
            if await branchExists(for: trial) {
                live.append(trial)
            } else {
                try? delete(trial.id)
            }
        }
        return live
    }

    nonisolated static func loadRecords() -> [LocalTrial] {
        (try? TrialRecords.all()) ?? []
    }

    nonisolated static func record(_ id: TrialID) -> LocalTrial? {
        (try? TrialRecords.record(id)) ?? nil
    }

    nonisolated static func save(_ trial: LocalTrial) throws {
        try TrialRecords.save(trial)
    }

    nonisolated static func delete(_ id: TrialID) throws {
        try TrialRecords.delete(id)
    }

    /// A trial stays reviewable while its branch exists, even if its worktree was removed (the diff falls back to repoPath).
    nonisolated static func branchExists(for trial: LocalTrial) async -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: trial.repoPath, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        do {
            try await Shell.run(["git", "rev-parse", "--verify", "--quiet", "refs/heads/\(trial.branch)"], in: trial.repoPath)
            return true
        } catch let failure as Shell.Failure {
            return failure.status != 1
        } catch {
            return true
        }
    }
}
