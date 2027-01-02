import Foundation
import LGTMSync
import Observation

/// Everything the app shows: the pairing, the Mac's index and reviews, and the actions the user queued.
@MainActor
@Observable
final class PhoneModel {
    private(set) var pairing: Pairing?
    private(set) var index: RemoteIndex?
    private(set) var refreshError: String?
    private(set) var isRefreshing = false
    private(set) var lastRefreshed: Date?
    /// The navigation stack's review keys; a deep link replaces it.
    var path: [String] = []
    var showsActivity = false
    private var state = PhoneState.load()
    /// Not observed: nothing shows it, and a view update that filled it would invalidate itself forever.
    @ObservationIgnored private var reviews: [String: RemoteReview] = [:]
    @ObservationIgnored private let cache = DocumentCache.shared
    /// Runs while the app is in front.
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var actionLoop: Task<Void, Never>?

    init() {
        pairing = PairingKeychain.load()
        if let pairing { index = readIndex(pairing) }
    }

    private var channel: SyncChannel? { pairing.map { SyncChannel(pairing: $0) } }

    /// What the user queued, without the read marks opening a review sends.
    var actions: [QueuedAction] { state.actions.filter { !$0.action.isReadMark } }

    /// Those on a PR include the ones on the trial it was published from, Publish among them.
    func actions(for key: String) -> [QueuedAction] {
        let trial = index?.item(key: key)?.publishedFrom
        return actions.filter { $0.action.review == key || (trial != nil && $0.action.review == trial) }
    }

    /// Whether the last try at publishing the review, or `group`, failed, so Publish As Is is offered.
    func publishFailed(on key: String, group: ReviewGroup.ID? = nil) -> Bool {
        let tries = actions(for: key).filter { $0.action.publishes(group: group) }
        return tries.max { $0.action.createdAt < $1.action.createdAt }?.state == .failed
    }

    var waitingCount: Int { actions.count { !$0.state.isFinished } }

    // MARK: - Pairing

    func pair(_ pairing: Pairing) throws {
        try PairingKeychain.save(pairing)
        if pairing != self.pairing {
            cache.clear()
            index = nil
            reviews = [:]
        }
        self.pairing = pairing
        stopRefreshing()
        startRefreshing()
    }

    func unpair() {
        PairingKeychain.delete()
        cache.clear()
        pairing = nil
        index = nil
        reviews = [:]
        path = []
    }

    // MARK: - Links

    /// `lgtm://pair?…` pairs; the others open what `PhoneLink` reads.
    func open(_ url: URL) {
        if let pairing = Pairing(url: url) {
            try? pair(pairing)
            return
        }
        switch PhoneLink(url: url) {
        case .review(let key):
            path = [key]
            followPublished()
        case .list: path = []
        case .activity: showsActivity = true
        case nil: break
        }
    }

    /// Debug builds open `LGTM_PAIRING` then `LGTM_OPEN` at launch, so a simulator run needs no taps.
    func openDebugLinks() {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        for name in ["LGTM_PAIRING", "LGTM_OPEN"] {
            if let url = environment[name].flatMap(URL.init(string:)) { open(url) }
        }
        #endif
    }

    // MARK: - Refreshing

    /// While the app is in front, the relay pushes: a request stays open for the index, and one for results while actions wait.
    func startRefreshing() {
        guard loop == nil else { return }
        loop = Task {
            await refresh()
            await followIndex()
        }
        followActions()
    }

    func stopRefreshing() {
        loop?.cancel()
        loop = nil
        actionLoop?.cancel()
        actionLoop = nil
    }

    private func followIndex() async {
        var failures = 0
        while !Task.isCancelled {
            let started = ContinuousClock.now
            let pause: Duration
            do {
                let changed = try await fetchIndex(wait: LongPoll.hold)
                failures = 0
                pause = LongPoll.pause(changed: changed, after: started.duration(to: .now))
            } catch {
                guard !Task.isCancelled else { return }
                refreshError = error.localizedDescription
                failures += 1
                pause = LongPoll.pause(failures: failures)
            }
            try? await Task.sleep(for: pause)
        }
    }

    /// Follows the unfinished actions until each has its result. Called again for a new one, so the open request names it too.
    private func followActions() {
        actionLoop?.cancel()
        guard loop != nil else { return }
        actionLoop = Task {
            var failures = 0
            while !Task.isCancelled, state.actions.contains(where: { !$0.state.isFinished }) {
                await sendUnsent()
                let started = ContinuousClock.now
                let pause: Duration
                do {
                    let changed = try await readResults(wait: LongPoll.hold)
                    failures = 0
                    pause = LongPoll.pause(changed: changed, after: started.duration(to: .now))
                } catch {
                    failures += 1
                    pause = LongPoll.pause(failures: failures)
                }
                try? await Task.sleep(for: pause)
            }
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await refreshActions()
        do {
            try await fetchIndex()
        } catch {
            if !Task.isCancelled { refreshError = error.localizedDescription }
        }
    }

    /// Reads the index if it changed, giving it up to `wait` seconds to; true when a new one came.
    @discardableResult
    private func fetchIndex(wait: Int = 0) async throws -> Bool {
        guard let pairing, let channel else { return false }
        let changed = try await fetch(DocumentID.index, on: channel, knownHash: cache.hash(of: DocumentID.index), wait: wait)
        guard pairing == self.pairing else { return false }
        if changed || index == nil {
            index = readIndex(pairing)
            forgetAppliedReads()
            followPublished()
        }
        refreshError = nil
        lastRefreshed = .now
        return changed
    }

    /// Moves an open trial on to the PR it was published as, with the comments typed on it.
    private func followPublished() {
        for position in path.indices {
            let trial = path[position]
            guard let pr = index?.published(from: trial)?.key else { continue }
            if let comments = state.draftComments.removeValue(forKey: trial), state.draftComments[pr] == nil {
                state.draftComments[pr] = comments
            }
            if let viewState = state.viewStates.removeValue(forKey: trial), state.viewStates[pr] == nil {
                state.viewStates[pr] = viewState
            }
            state.save()
            path[position] = pr
        }
    }

    /// The review as last fetched, from memory or the cache, without the network.
    func cachedReview(_ key: String) async -> RemoteReview? {
        if let review = reviews[key] { return review }
        return await openReview(key)
    }

    /// Opens the cached document off the main actor, where a big one would freeze the app.
    private func openReview(_ key: String) async -> RemoteReview? {
        guard let pairing else { return nil }
        let review = await Self.decode(RemoteReview.self, id: DocumentID.review(key), cache: cache, pairing: pairing)
        if pairing == self.pairing { reviews[key] = review }
        return review
    }

    /// Fetches the review when the index says it changed, or when nothing is cached; nil when the Mac didn't publish it.
    func loadReview(_ key: String) async throws -> RemoteReview? {
        guard let channel else { return nil }
        let id = DocumentID.review(key)
        let wanted = index?.item(key: key)?.document?.hash
        let cached = cache.hash(of: id)
        if cached == nil || wanted == nil || wanted != cached, try await fetch(id, on: channel, knownHash: cached) {
            return await openReview(key)
        }
        return await cachedReview(key)
    }

    /// The repo's people as last fetched, for the reviewer search to start on.
    func cachedPeople(_ repo: String) async -> RemotePeople? {
        guard let pairing else { return nil }
        return await Self.decode(RemotePeople.self, id: DocumentID.people(repo), cache: cache, pairing: pairing)
    }

    /// The repo's people as the relay has them now, else the cached ones.
    func loadPeople(_ repo: String) async -> RemotePeople? {
        let id = DocumentID.people(repo)
        if let channel { _ = try? await fetch(id, on: channel, knownHash: cache.hash(of: id)) }
        return await cachedPeople(repo)
    }

    /// Stores what the relay has if it differs from `knownHash`; true when something new came.
    private func fetch(_ id: String, on channel: SyncChannel, knownHash: String?, wait: Int = 0) async throws -> Bool {
        guard let (sealed, hash) = try await channel.client.document(id, knownHash: knownHash, wait: wait),
              channel.pairing == pairing else { return false }
        cache.store(id, sealed: sealed, hash: hash)
        return true
    }

    @concurrent private nonisolated static func decode<T: Decodable & Sendable>(
        _ type: T.Type, id: String, cache: DocumentCache, pairing: Pairing
    ) async -> T? {
        open(type, id: id, cache: cache, pairing: pairing)
    }

    private nonisolated static func open<T: Decodable>(_ type: T.Type, id: String, cache: DocumentCache, pairing: Pairing) -> T? {
        guard let sealed = cache.sealed(id) else { return nil }
        return try? Sealer(key: pairing.key).open(type, from: sealed, as: .document(id))
    }

    // MARK: - Actions

    /// Queues an action on the review `key`, at the head the phone shows for it.
    func queue(_ kind: RemoteAction.Kind, on key: String, title: String) {
        let item = index?.item(key: key)
        let target = item?.target ?? index?.inboxEntry(reviewKey: key)?.target
        let head = reviews[key]?.headSha ?? item?.headSha
        let action = RemoteAction(review: key, target: target, headSha: head, kind: kind)
        add(QueuedAction(action: action, reviewTitle: title, state: .unsent, updatedAt: .now))
    }

    /// Opening a review marks it read on the Mac, as opening it there does; the list clears it now.
    func markRead(_ key: String) {
        guard index?.hasUnread(key: key) == true else { return }
        queue(.markRead, on: key, title: "")
        index = index?.markingRead([key])
    }

    /// The index with the reads and done marks the Mac hasn't published yet already applied.
    private func readIndex(_ pairing: Pairing) -> RemoteIndex? {
        guard let index = Self.open(RemoteIndex.self, id: DocumentID.index, cache: cache, pairing: pairing) else { return nil }
        let pending = state.actions.filter { $0.action.isReadMark && !Self.reached($0, index) }
        return withPendingEdits(
            withoutPendingSuggestions(withoutPendingDone(index.markingRead(Set(pending.map(\.action.review))))))
    }

    /// Shows group edits, project snoozes and discards made here until the Mac publishes an index with them, or they fail.
    private func withPendingEdits(_ index: RemoteIndex) -> RemoteIndex {
        state.actions.reversed().reduce(index) { result, queued in
            guard queued.state != .failed, queued.state != .refused, !Self.reached(queued, index) else { return result }
            switch queued.action.kind {
            case .group(let edit): return result.applying(edit)
            case .snoozeProject(let id, let until): return result.snoozing(project: id, until: until)
            case .unsnoozeProject(let id): return result.snoozing(project: id, until: nil)
            case .discard: return result.discarding(queued.action.review)
            default: return result
            }
        }
    }

    /// Snoozes a project, or ends its snooze when `until` is nil.
    func snooze(_ section: RemoteIndex.Section, until: Date?) {
        guard let id = section.projectID else { return }
        queue(until.map { .snoozeProject(id: id, until: $0) } ?? .unsnoozeProject(id: id), on: "", title: section.title)
        index = index?.snoozing(project: id, until: until)
    }

    /// Takes a trial off the list now; it comes back if the Mac can't discard it.
    func discard(_ key: String, title: String, deletingBranch: Bool) {
        queue(.discard(deletingBranch: deletingBranch), on: key, title: title)
        index = index?.discarding(key)
    }

    func edit(_ edit: RemoteAction.GroupEdit, title: String) {
        queue(.group(edit), on: "", title: title)
        index = index?.applying(edit)
    }

    /// Hide queued suggestions until a fresh index confirms the change or the action fails.
    private func withoutPendingSuggestions(_ index: RemoteIndex) -> RemoteIndex {
        let hidden = Set(state.actions.compactMap { queued -> String? in
            guard queued.state != .failed, queued.state != .refused, !Self.reached(queued, index) else { return nil }
            switch queued.action.kind {
            case .createProject(let id, _, _), .dismissSuggestion(let id): return id
            default: return nil
            }
        })
        var result = index
        result.suggestions?.removeAll { hidden.contains($0.id) }
        return result
    }

    /// Drops inbox threads marked done here until the Mac publishes an index without them, or the mark fails.
    private func withoutPendingDone(_ index: RemoteIndex) -> RemoteIndex {
        let done = Set(state.actions.compactMap { queued -> String? in
            guard case .markDone(let thread) = queued.action.kind, queued.state != .failed, queued.state != .refused,
                  !Self.reached(queued, index) else { return nil }
            return thread
        })
        guard !done.isEmpty else { return index }
        var index = index
        index.inbox.removeAll { done.contains($0.id) }
        return index
    }

    /// Drops read marks the published index already reflects.
    private func forgetAppliedReads() {
        guard let index else { return }
        state.actions.removeAll { $0.action.isReadMark && Self.reached($0, index) }
        state.save()
    }

    /// The Mac ran it before it wrote `index`, so the index shows it.
    private static func reached(_ read: QueuedAction, _ index: RemoteIndex) -> Bool {
        read.state.isFinished && read.updatedAt <= index.generatedAt
    }

    /// Reviewer changes made here that the published review doesn't show yet, oldest first.
    func reviewerChanges(for key: String) -> [ReviewerChange] {
        state.actions.reversed().compactMap { queued in
            guard case .reviewer(let change) = queued.action.kind, queued.action.review == key,
                  queued.state != .failed, queued.state != .refused, index.map({ !Self.reached(queued, $0) }) ?? true else { return nil }
            return change
        }
    }

    /// Marks an inbox thread done; it names no review.
    func markDone(_ entry: RemoteIndex.InboxEntry) {
        let action = RemoteAction(review: "", target: nil, headSha: nil, kind: .markDone(thread: entry.id))
        add(QueuedAction(action: action, reviewTitle: entry.title, state: .unsent, updatedAt: .now))
        index = index.map(withoutPendingDone)
    }

    private func add(_ queued: QueuedAction) {
        state.actions.insert(queued, at: 0)
        index = index.map(withoutPendingSuggestions)
        state.actions = Array(state.actions.prefix(PhoneState.keptActions))
        state.save()
        Task {
            await sendUnsent()
            followActions()
        }
    }

    /// Sends what couldn't reach the relay before, oldest first, then reads the results that came in.
    func refreshActions() async {
        await sendUnsent()
        _ = try? await readResults()
    }

    /// Reads the results that came in, giving the first up to `wait` seconds to; true when there were any.
    private func readResults(wait: Int = 0) async throws -> Bool {
        let waiting = state.actions.filter { $0.state == .queued }.map(\.id)
        guard !waiting.isEmpty, let channel else { return false }
        let results = try await channel.results(for: waiting, wait: wait)
        var discarded: [String] = []
        for result in results {
            update(result.id) { queued in
                queued.state = switch result.outcome {
                case .done: .done
                case .failed: .failed
                case .refused: .refused
                }
                queued.message = result.message
                queued.updatedAt = result.finishedAt
                // The same branch registered again would show them.
                if case .discard = queued.action.kind, result.outcome == .done {
                    discarded.append(queued.action.review)
                }
            }
        }
        for key in discarded { (state.draftComments[key], state.viewStates[key]) = (nil, nil) }
        if !results.isEmpty {
            state.save()
            // A failed done mark brings its thread back, and a failed discard its trial.
            if let pairing { index = readIndex(pairing) }
        }
        return !results.isEmpty
    }

    private func sendUnsent() async {
        guard let channel else { return }
        for queued in state.actions.reversed() where queued.state == .unsent {
            do {
                try await channel.send(queued.action)
                update(queued.id) { $0.state = .queued; $0.updatedAt = .now }
            } catch {
                guard !Task.isCancelled else { break }
                update(queued.id) { $0.message = "Not sent yet: \(error.localizedDescription)" }
            }
        }
        state.save()
    }

    private func update(_ id: UUID, _ change: (inout QueuedAction) -> Void) {
        guard let index = state.actions.firstIndex(where: { $0.id == id }) else { return }
        change(&state.actions[index])
    }

    func clearFinished() {
        state.actions.removeAll { $0.state.isFinished }
        state.save()
    }

    // MARK: - Page state

    func draftComments(_ key: String) -> [JSONValue] { state.draftComments[key] ?? [] }

    func setDraftComments(_ comments: [JSONValue], for key: String) {
        state.draftComments[key] = comments.isEmpty ? nil : comments
        state.save()
    }

    func viewState(_ key: String) -> String? { state.viewStates[key] }

    func setViewState(_ viewState: String?, for key: String) {
        state.viewStates[key] = viewState
        state.save()
    }
}
