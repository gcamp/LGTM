import AppKit
import Observation

/// Polls the GitHub notifications inbox into `AppStore.inbox` and keeps read/done in sync with GitHub.
@MainActor
@Observable
final class InboxPoller {
    private(set) var lastRefreshed: Date?
    private(set) var isRefreshing = false
    private(set) var lastError: String?

    /// Prints the `gh` commands for read and done instead of running them, for debug runs on the real account.
    @ObservationIgnored var dryRun = false
    /// Whether the last poll got a new list rather than a 304.
    @ObservationIgnored private(set) var lastPollChanged = false
    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    @ObservationIgnored private var validators: InboxValidators?
    @ObservationIgnored private var pollInterval = InboxPolling.defaultInterval
    /// What GitHub last listed, before the user's local marks.
    @ObservationIgnored private var fetched: [InboxItem] = []
    @ObservationIgnored private var detailsCache: [String: InboxDetails] = [:]
    @ObservationIgnored private var overrides = InboxOverrides()
    /// Thread updates seen by the previous poll; nil until the first one, so launch doesn't notify.
    @ObservationIgnored private var seen: [InboxItem.ID: Date]?
    @ObservationIgnored private var lastOpened: (id: InboxItem.ID, at: Date)?
    /// The user's numeric GitHub id, for the notification referrer; cached so pages open with it before the first poll.
    @ObservationIgnored private var userId = UserDefaults.standard.object(forKey: Preferences.githubUserIdKey) as? Int
    @ObservationIgnored private var checkedUserId = false

    init(store: AppStore) {
        self.store = store
    }

    func start() {
        guard defaultsObserver == nil else { return }
        Notifier.onThreadOpened = { [weak self] id in self?.openedFromNotification(id) }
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
            loop = Task { await self.run() }
        } else if let loop {
            loop.cancel()
            self.loop = nil
            fetched = []
            validators = nil
            seen = nil
            overrides = InboxOverrides()
            detailsCache = [:]
            lastError = nil
            lastRefreshed = nil
            publish()
        }
    }

    private func run() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(pollInterval))
        }
    }

    func refresh() async {
        guard !isRefreshing, Preferences.showsInbox else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        if !checkedUserId { await loadUserId() }
        do {
            let result = try await NotificationsClient.fetch(since: validators)
            // Turned off while this poll was in flight.
            guard Preferences.showsInbox else { return }
            switch result {
            case .notModified(let interval):
                pollInterval = interval
                lastPollChanged = false
            case .modified(let items, let validators, let interval):
                fetched = items
                lastPollChanged = true
                self.validators = validators
                pollInterval = interval
                overrides.prune(keeping: items)
            }
            await enrich()
            guard Preferences.showsInbox else { return }
            publish()
            notifyNewThreads()
            lastError = nil
            lastRefreshed = .now
        } catch {
            lastError = GitHubClient.describe(error)
        }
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

    private func publish() {
        let items = overrides.apply(to: fetched)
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

    // MARK: - Actions

    func item(_ id: InboxItem.ID) -> InboxItem? {
        store.inbox.first { $0.id == id }
    }

    /// Opens the thread's page and marks it read on GitHub.
    func open(_ item: InboxItem) {
        // A double-click in the sidebar also delivers the single click.
        if let lastOpened, lastOpened.id == item.id, Date.now.timeIntervalSince(lastOpened.at) < 1 { return }
        lastOpened = (item.id, .now)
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

    @discardableResult
    func markDone(_ items: [InboxItem]) -> Task<Void, Never> {
        for item in items { overrides.done[item.id] = item.updatedAt }
        publish()
        return Task {
            for item in items {
                if await !send(NotificationsClient.markDoneCommand(item.id)) { overrides.done[item.id] = nil }
            }
            publish()
        }
    }

    @discardableResult
    func markAllDone() -> Task<Void, Never> {
        markDone(store.inbox)
    }

    /// The system notification already opened the page.
    private func openedFromNotification(_ id: InboxItem.ID) {
        guard let item = fetched.first(where: { $0.id == id }) else { return }
        markRead([item])
    }

    private func send(_ command: [String]) async -> Bool {
        if dryRun {
            print("dry run: \(command.joined(separator: " "))")
            return true
        }
        do {
            try await Shell.run(command)
            return true
        } catch {
            lastError = GitHubClient.describe(error)
            return false
        }
    }
}
