import Foundation

/// Mirrors the `trials` table into AppStore.localTrials; reloaded when the database reports a change.
@MainActor
final class TrialStore {
    private let store: AppStore
    private let reloads = Debouncer()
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
        // The first frame gets every trial a ref file vouches for; the reload asks git about the rest.
        store.localTrials = Self.checkedRecords().filter(\.hasRef).map(\.trial)
        reloads.schedule(after: .zero, reload)
    }

    func scheduleReload() {
        reloads.schedule(reload)
    }

    private func reload() async {
        let trials = await Self.loadLiveTrials()
        guard !Task.isCancelled else { return }
        if store.localTrials != trials { store.localTrials = trials }
        store.pruneSnoozes(trials: trials)
    }

    // MARK: - Records

    /// Reads every record, deletes those whose branch is gone, newest first.
    nonisolated static func loadLiveTrials() async -> [LocalTrial] {
        var live: [LocalTrial] = []
        for (trial, hasRef) in checkedRecords() {
            let exists = hasRef ? true : await branchExists(for: trial)
            if exists {
                live.append(trial)
            } else {
                try? delete(trial.id)
            }
        }
        return live
    }

    /// Every record with its PR's repo filled in, and whether a ref file shows its branch, which spares a `git` run.
    nonisolated static func checkedRecords() -> [(trial: LocalTrial, hasRef: Bool)] {
        var refs = RefFiles()
        return loadRecords().map { record in
            var trial = record
            if trial.draftPRNumber != nil, trial.draftPRRepo == nil {
                trial.draftPRRepo = RepoLocator.originSlug(ofCheckout: trial.repoPath)
            }
            return (trial, refs.contains(trial.branch, in: trial.repoPath))
        }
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

/// Branches read from a repository's ref files, instead of a `git` process per trial, which took seconds at launch.
struct RefFiles {
    /// Git directory → the branches its packed-refs lists.
    private var packed: [String: Set<String>] = [:]

    /// False means ask git: the branch may be gone, or the repo keeps refs elsewhere (a worktree, reftable).
    mutating func contains(_ branch: String, in repoPath: String) -> Bool {
        let gitDir = URL(fileURLWithPath: repoPath).appendingPathComponent(".git").path
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: "\(gitDir)/refs/heads/\(branch)", isDirectory: &isDirectory), !isDirectory.boolValue {
            return true
        }
        return packedBranches(in: gitDir).contains(branch)
    }

    private mutating func packedBranches(in gitDir: String) -> Set<String> {
        if let branches = packed[gitDir] { return branches }
        let text = (try? String(contentsOfFile: "\(gitDir)/packed-refs", encoding: .utf8)) ?? ""
        let prefix = " refs/heads/"
        var branches: Set<String> = []
        for line in text.split(separator: "\n") {
            guard let range = line.range(of: prefix), !line.hasPrefix("#"), !line.hasPrefix("^") else { continue }
            branches.insert(String(line[range.upperBound...]))
        }
        packed[gitDir] = branches
        return branches
    }
}
