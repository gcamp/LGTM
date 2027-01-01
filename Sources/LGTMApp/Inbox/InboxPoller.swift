import AppKit
import Observation

/// Polls the GitHub notifications inbox into `AppStore.inbox` and keeps read/done in sync with GitHub.
@MainActor
@Observable
final class InboxPoller {
    private(set) var lastRefreshed: Date?
    private(set) var isRefreshing = false
    private(set) var lastError: String?

    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    @ObservationIgnored private var validators: InboxValidators?
    @ObservationIgnored private var lastFullFetch: Date?
    @ObservationIgnored private var lastRequest: Date?
    /// The next poll refetches every page, to drop threads marked done elsewhere.
    @ObservationIgnored private var wantsFullFetch = false
    /// The wait between polls, cancelled to poll early.
    @ObservationIgnored private var pause: Task<Void, Never>?
    @ObservationIgnored private var pollInterval = InboxPolling.defaultInterval
    /// What GitHub last listed, before the user's local marks.
    @ObservationIgnored private var fetched: [InboxItem] = []
    @ObservationIgnored private var detailsCache: [String: InboxDetails] = [:]
    @ObservationIgnored private var overrides = InboxOverrides(done: InboxDoneMarks.load())
    /// Threads selected in the main window, which stay listed when GitHub drops them.
    @ObservationIgnored private var held: Set<InboxItem.ID> = []
    /// Thread updates seen by the previous poll; nil until the first one, so launch doesn't notify.
    @ObservationIgnored private var seen: [InboxItem.ID: Date]?
    /// The user's numeric GitHub id, for the notification referrer; cached so pages open with it before the first poll.
    @ObservationIgnored private var userId = UserDefaults.standard.object(forKey: Preferences.githubUserIdKey) as? Int
    @ObservationIgnored private var checkedUserId = false

    init(store: AppStore) {
        self.store = store
    }

    func start() {
        guard defaultsObserver == nil else { return }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.followSetting() }
        }
        followSetting()
    }

    /// Polls only while "Show GitHub inbox" is on; turning it off forgets the inbox.
    private func followSetting() {
        if Preferences.showsInbox {
            guard loop == nil else { return }
            showCachedInbox()
            loop = Task { await self.run() }
        } else if let loop {
            loop.cancel()
            pause?.cancel()
            self.loop = nil
            fetched = []
            validators = nil
            lastFullFetch = nil
            lastRequest = nil
            seen = nil
            overrides.read = [:]
            detailsCache = [:]
            lastError = nil
            lastRefreshed = nil
            publish()
        }
    }

    /// Until the first poll answers, which takes seconds, the threads the last one listed.
    private func showCachedInbox() {
        guard fetched.isEmpty, let cached = LaunchCache.load([InboxItem].self, from: LaunchCache.inbox) else { return }
        fetched = cached
        publish()
    }

    private func run() async {
        while !Task.isCancelled {
            let wait = lastRequest.map { pollInterval - Date.now.timeIntervalSince($0) } ?? 0
            if wait > 0 {
                let pause = Task { _ = try? await Task.sleep(for: .seconds(wait)) }
                self.pause = pause
                await pause.value
                continue
            }
            await GitHubWork.$purpose.withValue(.poll) { await refresh() }
        }
    }

    /// Refetches every page as soon as X-Poll-Interval allows, e.g. when the user comes back to the window.
    func refreshAllSoon() {
        wantsFullFetch = true
        pause?.cancel()
    }

    func refresh() async {
        await GitHubWork.$surface.withValue(.inbox) { await fetchInbox() }
    }

    private func fetchInbox() async {
        guard !isRefreshing, Preferences.showsInbox else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        if !checkedUserId { await loadUserId() }
        do {
            let validators = wantsFullFetch ? nil : currentValidators
            wantsFullFetch = false
            lastRequest = .now
            let result = try await NotificationsClient.fetch(since: validators)
            // Turned off while this poll was in flight.
            guard Preferences.showsInbox else { return }
            switch result {
            case .notModified(let interval):
                pollInterval = interval
            case .modified(let items, let validators, let interval):
                fetched = items
                self.validators = validators
                lastFullFetch = .now
                pollInterval = interval
                overrides.prune(keeping: items)
                saveDone()
            }
            await enrich()
            guard Preferences.showsInbox else { return }
            publish()
            LaunchCache.save(fetched, as: LaunchCache.inbox)
            notifyNewThreads()
            lastError = nil
            lastRefreshed = .now
        } catch {
            lastError = error.userMessage
        }
    }

    /// A 304 only vouches for the first page, so every few minutes all pages are refetched to drop threads done further down.
    private var currentValidators: InboxValidators? {
        guard let lastFullFetch, Date.now.timeIntervalSince(lastFullFetch) < InboxPolling.fullFetchInterval else { return nil }
        return validators
    }

    /// Once per launch, in case `gh` switched accounts.
    private func loadUserId() async {
        guard let output = try? await Shell.run(["gh", "api", "user", "--jq", ".id"]),
              let id = Int(output.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return }
        checkedUserId = true
        userId = id
        UserDefaults.standard.set(id, forKey: Preferences.githubUserIdKey)
    }

    /// The thread's page with GitHub's notification bar.
    func pageURL(for item: InboxItem) -> URL {
        NotificationReferrer.url(item.url, threadId: item.id, userId: userId)
    }

    /// Fetches details for threads not cached at their current update; pending CI is refetched every poll.
    private func enrich() async {
        detailsCache = detailsCache.filter { $0.value.ci != .pending }
        let missing = fetched.filter { item in item.detailsKey.map { detailsCache[$0] == nil } ?? false }
        if !missing.isEmpty {
            let details = await NotificationsClient.details(for: missing)
            for item in missing {
                if let key = item.detailsKey, let found = details[item.id] { detailsCache[key] = found }
            }
        }
        let keys = Set(fetched.compactMap(\.detailsKey))
        detailsCache = detailsCache.filter { keys.contains($0.key) }
        for index in fetched.indices {
            fetched[index].details = fetched[index].detailsKey.flatMap { detailsCache[$0] }
        }
    }

    /// Call when the main window's selection changes; a thread GitHub dropped leaves once the user moves off it.
    func hold(_ ids: Set<InboxItem.ID>) {
        guard held != ids else { return }
        held = ids
        publish()
    }

    private func publish() {
        let items = overrides.apply(to: fetched, holding: held, previous: store.inbox)
        if store.inbox != items { store.inbox = items }
    }

    private func notifyNewThreads() {
        let current = Dictionary(fetched.map { ($0.id, $0.updatedAt) }, uniquingKeysWith: max)
        defer { seen = current }
        guard let seen else { return }
        for item in InboxOverrides.newThreads(in: overrides.apply(to: fetched), previous: seen) {
            Notifier.post(
                title: "\(item.reasonLabel): \(item.location)", body: item.title, url: pageURL(for: item), kind: .githubNotification,
                threadId: item.id)
        }
    }

    /// Debug snapshots: shows `unread` as unread and drops `done` as if marked done on github.com.
    func simulate(unread: Set<InboxItem.ID>, done: Set<InboxItem.ID>) {
        for index in fetched.indices where unread.contains(fetched[index].id) { fetched[index].unread = true }
        fetched.removeAll { done.contains($0.id) }
        publish()
    }

    /// Debug snapshots: lists made-up threads, e.g. kinds the account's inbox doesn't have.
    func simulate(adding items: [InboxItem]) {
        fetched = (fetched + items).sorted { $0.updatedAt > $1.updatedAt }
        publish()
    }

    // MARK: - Actions

    func item(_ id: InboxItem.ID) -> InboxItem? {
        store.inbox.first { $0.id == id }
    }

    /// Opens the thread's page, or `url` when the user navigated from it, in the default browser and marks it read.
    func openInBrowser(_ item: InboxItem) {
        NSWorkspace.shared.open(pageURL(for: item))
        if item.unread { markRead([item]) }
    }

    @discardableResult
    func markRead(_ items: [InboxItem]) -> Task<Void, Never> {
        for item in items { overrides.read[item.id] = item.updatedAt }
        publish()
        return Task {
            for item in items {
                if await !send(NotificationsClient.markReadCommand(item.id)) { overrides.read[item.id] = nil }
            }
            publish()
        }
    }

    /// What opening a review acknowledges: its notifications, Claude's replies and its return from a snooze.
    func markRead(_ target: ReviewTarget) throws {
        try store.replyStore.markRead(target)
        let unread = store.rowNotifications(target).filter(\.unread)
        if !unread.isEmpty { markRead(unread) }
        store.markSnoozeSeen(target)
    }

    /// For a sidebar row that got something new while it was selected.
    func markRead(_ row: SidebarSelection) {
        switch row {
        case .review(let target):
            try? markRead(target)
        case .inbox(let id):
            guard let item = item(id) else { return }
            if item.unread { markRead([item]) }
            if let target = InboxSubject(item).reviewTarget { try? store.replyStore.markRead(target) }
        case .project, .group:
            break
        }
    }

    @discardableResult
    func markDone(_ items: [InboxItem]) -> Task<Void, Never> {
        for item in items { overrides.done[item.id] = item.updatedAt }
        store.history.record(items.map { HistoryEntry(thread: $0) })
        saveDone()
        publish()
        return Task {
            for item in items {
                if await !send(NotificationsClient.markDoneCommand(item.id)) { overrides.done[item.id] = nil }
            }
            saveDone()
            publish()
        }
    }

    /// Whether GitHub still lists a thread marked done here, so taking the mark off brings it back.
    func canRestore(_ id: InboxItem.ID) -> Bool {
        overrides.done[id] != nil && fetched.contains { $0.id == id }
    }

    /// Takes the done mark off threads GitHub still lists, which puts them back in the inbox.
    func restore(_ ids: [InboxItem.ID]) {
        let restorable = ids.filter(canRestore)
        guard !restorable.isEmpty else { return }
        for id in restorable { overrides.done[id] = nil }
        saveDone()
        publish()
    }

    private func saveDone() {
        guard !GitHubWrites.dryRun else { return }
        InboxDoneMarks.save(overrides.done)
    }

    /// The user pressed Done in the notification bar of the thread's page in the main window.
    func doneOnPage(_ id: InboxItem.ID) {
        guard let item = item(id) else { return }
        markDone([item])
    }

    /// Subscribes to or mutes the thread; false when GitHub refused.
    func setSubscribed(_ subscribed: Bool, _ item: InboxItem) async -> Bool {
        await send(subscribed ? NotificationsClient.subscribeCommand(item.id) : NotificationsClient.unsubscribeCommand(item.id))
    }

    /// Whether "Mark all as done" asks first; a lone thread is marked right away, like its own Done button.
    static func confirmsMarkingAllDone(_ items: [InboxItem]) -> Bool { items.count > 1 }

    /// The Inbox section's threads; those shown on a PR's row stay.
    @discardableResult
    func markAllDone() -> Task<Void, Never> {
        markDone(store.inboxList)
    }

    /// Threads about PRs that were merged or closed, which their row showed until then.
    func markDone(aboutPullRequests keys: Set<String>) {
        let items = store.inbox.filter { $0.pullRequestRef.map { keys.contains($0.key) } ?? false }
        if !items.isEmpty { markDone(items) }
    }

    private func send(_ command: [String]) async -> Bool {
        if GitHubWrites.dryRun {
            GitHubWrites.printSkipped(command)
            return true
        }
        do {
            try await Shell.run(command)
            return true
        } catch {
            lastError = error.userMessage
            return false
        }
    }
}
