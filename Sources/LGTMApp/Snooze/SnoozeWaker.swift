import AppKit
import Foundation

/// What the snooze sheet opens on: the presets, or straight to a date or a blocking PR.
enum SnoozePickerMode: Hashable {
    case presets, date, blocker
}

/// The snooze sheet for the reviews selected in the window, asked from the menus or the review header.
struct SnoozePrompt: Identifiable, Hashable {
    var targets: [ReviewTarget]
    var mode: SnoozePickerMode = .presets
    var id: [ReviewTarget] { targets }
}

extension AppStore {
    /// The snooze still holding a review back; nil once it woke.
    func snooze(for target: ReviewTarget) -> SnoozeRecord? {
        guard let record = snoozes[target.snoozeKey], record.isActive else { return nil }
        return record
    }

    func isSnoozed(_ target: ReviewTarget) -> Bool {
        snooze(for: target) != nil
    }

    func isBackFromSnooze(_ target: ReviewTarget) -> Bool {
        snoozes[target.snoozeKey]?.wokeAt != nil
    }

    /// A review, comment or CI failure since the user last looked at the snoozed PR.
    func hasActivityWhileSnoozed(_ target: ReviewTarget) -> Bool {
        guard let record = snooze(for: target), let pr = listedPR(target) else { return false }
        return record.hasActivity(pr)
    }

    func snooze(_ targets: [ReviewTarget], wake: SnoozeWake, note: String?) {
        var changes: [String: SnoozeRecord?] = [:]
        for target in targets {
            let record = SnoozeRecord(wake: wake, note: note, at: .now, pr: listedPR(target))
            snoozes[target.snoozeKey] = record
            changes[target.snoozeKey] = record
        }
        SnoozedItems.save(changes)
    }

    func unsnooze(_ targets: [ReviewTarget]) {
        var changes: [String: SnoozeRecord?] = [:]
        for target in targets {
            snoozes[target.snoozeKey] = nil
            changes.updateValue(nil, forKey: target.snoozeKey)
        }
        SnoozedItems.save(changes)
    }

    /// Looking at a review clears its activity and "Back from snooze" dots.
    func markSnoozeSeen(_ target: ReviewTarget) {
        let key = target.snoozeKey
        guard var record = snoozes[key] else { return }
        if record.isActive {
            let before = record
            record.markSeen(listedPR(target))
            guard record != before else { return }
            snoozes[key] = record
            SnoozedItems.save([key: record])
        } else {
            snoozes[key] = nil
            SnoozedItems.save([key: nil])
        }
    }

    /// Picks up snoozes the `lgtm` CLI wrote, and trial blockers that publishing moved to their PR. The CLI can't see the
    /// PR, so its snoozes get their activity baseline here.
    func reloadSnoozes() {
        var loaded = SnoozedItems.load()
        var baselined: [String: SnoozeRecord?] = [:]
        for (key, record) in loaded where record.isActive && record.seenUpdatedAt == nil {
            guard let target = ReviewTarget(snoozeKey: key), let pr = listedPR(target) else { continue }
            loaded[key]?.markSeen(pr)
            baselined[key] = loaded[key]
        }
        if !baselined.isEmpty { SnoozedItems.save(baselined) }
        if loaded != snoozes { snoozes = loaded }
    }

    /// Wakes the due snoozes and returns their keys.
    func wakeSnoozes(at now: Date, closedBlockers: Set<PullRequestRef> = []) -> [String] {
        // The database is the truth: a trial blocker published a moment ago must not read as discarded.
        reloadSnoozes()
        let due = SnoozedItems.dueKeys(snoozes, at: now, closedBlockers: closedBlockers, liveTrials: liveTrialIds)
        guard !due.isEmpty else { return [] }
        var changes: [String: SnoozeRecord?] = [:]
        for key in due {
            snoozes[key]?.wokeAt = now
            changes[key] = snoozes[key]
        }
        SnoozedItems.save(changes)
        return due
    }

    /// `openPRs` after a successful poll, `trials` once the trial registry has been read.
    func pruneSnoozes(openPRs: [RemotePR]? = nil, trials: [LocalTrial]? = nil) {
        if let trials { liveTrialIds = Set(trials.map(\.id)) }
        let pruned = SnoozedItems.pruned(
            snoozes, openPRs: openPRs.map { Set($0.map(\.id)) }, trials: trials.map { Set($0.map(\.id)) })
        guard pruned != snoozes else { return }
        let removed = Set(snoozes.keys).subtracting(pruned.keys)
        snoozes = pruned
        SnoozedItems.save(Dictionary(uniqueKeysWithValues: removed.map { ($0, SnoozeRecord?.none) }))
    }

    /// The PRs active snoozes wait on.
    var snoozeBlockers: Set<PullRequestRef> {
        Set(snoozes.values.filter(\.isActive).flatMap(\.blockers))
    }
}

/// Looks up the state of every PR a snooze waits on, in one GraphQL request.
enum BlockerLookup {
    /// The blockers that are merged or closed. A missing PR counts as neither, so a typo never wakes early.
    static func closed(_ blockers: Set<PullRequestRef>) async throws -> Set<PullRequestRef> {
        let ordered = blockers.sorted { ($0.repo, $0.number) < ($1.repo, $1.number) }
        guard !ordered.isEmpty else { return [] }
        var variables: [(key: String, value: any Sendable)] = []
        for (index, blocker) in ordered.enumerated() {
            guard let (owner, name) = GitHubRepo.split(blocker.repo) else { continue }
            variables += [("o\(index)", owner), ("n\(index)", name), ("p\(index)", blocker.number)]
        }
        // One repository that can't be resolved fails the call; the others are still in the response.
        let data = try await GraphQL.runKeepingPartialData(query(count: ordered.count), GraphQL.Variables(variables))
        let repositories = try GraphQL.partialData([String: Repository?].self, from: data)
        var result: Set<PullRequestRef> = []
        for (index, blocker) in ordered.enumerated() {
            guard let state = repositories?["b\(index)"]??.pullRequest?.state else { continue }
            if state == "MERGED" || state == "CLOSED" { result.insert(blocker) }
        }
        return result
    }

    static func query(count: Int) -> String {
        let variables = (0..<count).map { "$o\($0): String!, $n\($0): String!, $p\($0): Int!" }.joined(separator: ", ")
        let fields = (0..<count).map { "b\($0): repository(owner: $o\($0), name: $n\($0)) { pullRequest(number: $p\($0)) { state } }" }
        return "query(\(variables)) { \(fields.joined(separator: " ")) }"
    }

    private struct Repository: Decodable {
        struct PullRequest: Decodable { var state: String }
        var pullRequest: PullRequest?
    }
}

/// Wakes snoozed items at their time, after sleep and at launch, and when the PR they wait on merges or closes.
@MainActor
final class SnoozeWaker {
    private let store: AppStore
    private var loop: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?

    init(store: AppStore) {
        self.store = store
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { await self.run() }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
    }

    /// Sleeps at most a minute, so a snooze added meanwhile or a clock change is picked up. The first check at
    /// launch waits for the first PR poll, so the notifications can name the PRs.
    private func run() async {
        while !Task.isCancelled {
            let next = SnoozedItems.nextWake(store.snoozes).map { $0.timeIntervalSinceNow } ?? 60
            try? await Task.sleep(for: .seconds(min(max(next, 1), 60)))
            check()
        }
    }

    func check() {
        announce(store.wakeSnoozes(at: .now))
    }

    /// After each PR poll: prunes closed PRs and wakes items whose blocking PR merged or closed.
    func pullRequestsRefreshed() async {
        store.pruneSnoozes(openPRs: store.remotePRs)
        check()
        let blockers = store.snoozeBlockers
        guard !blockers.isEmpty, let closed = try? await BlockerLookup.closed(blockers), !closed.isEmpty else { return }
        announce(store.wakeSnoozes(at: .now, closedBlockers: closed))
    }

    private func announce(_ keys: [String]) {
        for key in keys {
            guard let target = ReviewTarget(snoozeKey: key), let item = store.sidebarItem(target) else { continue }
            let note = store.snoozes[key]?.note.map { "\n\($0)" } ?? ""
            switch item {
            case .pullRequest(let pr):
                Notifier.post(
                    title: "Back from snooze: \(pr.repo)#\(pr.number)", body: pr.title + note, url: pr.url, kind: .snoozeEnded,
                    reviewKey: key)
            case .trial(let trial):
                Notifier.post(
                    title: "Back from snooze: \(trial.branch)", body: trial.title + note, url: nil, kind: .snoozeEnded, reviewKey: key)
            }
        }
    }
}
