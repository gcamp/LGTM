import CoreServices
import Foundation

/// Mirrors ~/.lgtm/trials/*.json into AppStore.localTrials and keeps it live with FSEvents.
@MainActor
final class TrialStore {
    private let store: AppStore
    private var stream: FSEventStreamRef?
    private var reloadTask: Task<Void, Never>?
    private var pruneTimer: Timer?

    init(store: AppStore) {
        self.store = store
    }

    func start() {
        guard stream == nil else { return }
        try? FileManager.default.createDirectory(at: PRDeskPaths.trials, withIntermediateDirectories: true)
        startEventStream()
        // Branches can disappear without touching the registry, so re-check them periodically.
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleReload() }
        }
        scheduleReload()
    }

    func stop() {
        pruneTimer?.invalidate()
        pruneTimer = nil
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        stream = nil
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

    private func startEventStream() {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let trialStore = Unmanaged<TrialStore>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { trialStore.scheduleReload() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [PRDeskPaths.trials.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags)
        else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    // MARK: - Registry files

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
        return live.sorted { $0.createdAt > $1.createdAt }
    }

    /// Records that decode; a file mid-write simply fails and is picked up on the next event.
    nonisolated static func loadRecords() -> [LocalTrial] {
        let files = (try? FileManager.default.contentsOfDirectory(at: PRDeskPaths.trials, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { StateCoding.load(LocalTrial.self, from: $0) }
    }

    nonisolated static func record(_ id: TrialID) -> LocalTrial? {
        StateCoding.load(LocalTrial.self, from: PRDeskPaths.trialRecord(id))
    }

    nonisolated static func save(_ trial: LocalTrial) throws {
        try StateCoding.save(trial, to: PRDeskPaths.trialRecord(trial.id))
    }

    nonisolated static func delete(_ id: TrialID) throws {
        let url = PRDeskPaths.trialRecord(id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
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
