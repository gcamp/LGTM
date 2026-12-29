import AppKit
import Observation

/// Keeps the phone's copy current and runs the phone's actions while the Mac is awake: a long poll on the relay
/// lands them in seconds, and waking drains what queued during sleep. Does nothing until the user pairs a phone.
@MainActor
@Observable
final class PhoneSync {
    private(set) var pairing: Pairing?
    private(set) var lastPublished: Date?
    private(set) var publishError: String?
    /// Why the last read of the action queue failed; nil while it works.
    private(set) var actionsError: String?

    /// The least time between two publishes, however often something asks for one.
    static let minimumInterval: Duration = .seconds(15)
    /// Publishes at least this often while awake, to pick up what nothing announces (inbox, snoozes waking).
    static let maximumInterval: Duration = .seconds(120)

    @ObservationIgnored private let pairingStore: PhonePairingStore
    @ObservationIgnored private let publisher: RemotePublisher
    @ObservationIgnored private let poller: PRPoller
    @ObservationIgnored private let executor: RemoteActionExecutor
    @ObservationIgnored private let log: RemoteActionLog
    @ObservationIgnored private let renewal = PhoneRenewal()
    @ObservationIgnored private var publishLoop: Task<Void, Never>?
    @ObservationIgnored private var actionLoop: Task<Void, Never>?
    @ObservationIgnored private var pause: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var asleep = false
    @ObservationIgnored private var wantsPublish = false
    @ObservationIgnored private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    /// How long a long poll holds; the relay caps it at 60 s.
    static let longPoll = 50
    /// Executed ids are kept past the relay's 30 days, after which nothing can replay them.
    static let actionMemory: TimeInterval = 45 * 86400

    init(
        store: AppStore, projects: ProjectStore, hub: ReviewHub, poller: PRPoller, inbox: InboxPoller, quickActions: QuickActionRunner,
        pairingStore: PhonePairingStore = .live, db: Database = .shared
    ) {
        self.pairingStore = pairingStore
        self.poller = poller
        let issues = IssueConversations()
        publisher = RemotePublisher(store: store, projects: projects, hub: hub, quickActions: quickActions, issues: issues)
        log = RemoteActionLog(db: db)
        let performer = AppActionPerformer(
            store: store, projects: projects, hub: hub, poller: poller, inbox: inbox, quickActions: quickActions, issues: issues)
        executor = RemoteActionExecutor(log: log, performer: performer)
    }

    var channel: SyncChannel? { pairing.map { SyncChannel(pairing: $0, session: session) } }

    /// Reads the pairing and, when there is one, starts publishing; follows sleep and wake either way.
    func start() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sleep() }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.wake() }
            },
        ]
        guard pairingStore.isPaired else { return }
        pairing = pairingStore.load()
        try? log.prune(before: .now.addingTimeInterval(-Self.actionMemory))
        resume()
    }

    /// Pairs with a new key, replacing any phone paired before.
    func pair(relay: URL) throws {
        suspend()
        pairing = try pairingStore.pair(relay: relay)
        publisher.reset()
        lastPublished = nil
        publishError = nil
        actionsError = nil
        resume()
    }

    func unpair() {
        suspend()
        pairingStore.unpair()
        pairing = nil
        lastPublished = nil
        publishError = nil
        actionsError = nil
    }

    /// Something the phone shows changed; publishes once the minimum interval allows.
    func publishSoon() {
        wantsPublish = true
        pause?.cancel()
    }

    private func sleep() {
        asleep = true
        suspend()
    }

    private func wake() {
        asleep = false
        resume()
    }

    private func resume() {
        guard pairing != nil, !asleep else { return }
        if publishLoop == nil { publishLoop = Task { await self.runPublishing() } }
        if actionLoop == nil { actionLoop = Task { await self.runActions() } }
        renewal.start()
    }

    private func suspend() {
        publishLoop?.cancel()
        publishLoop = nil
        actionLoop?.cancel()
        actionLoop = nil
        renewal.stop()
        pause?.cancel()
    }

    private func runPublishing() async {
        await firstPoll()
        while !Task.isCancelled, let channel {
            wantsPublish = false
            do {
                try await publisher.publish(to: channel)
                lastPublished = .now
                publishError = nil
            } catch is CancellationError {
                return
            } catch {
                publishError = error.userMessage
                publisher.reset()
            }
            try? await Task.sleep(for: Self.minimumInterval)
            if wantsPublish { continue }
            let pause = Task { _ = try? await Task.sleep(for: Self.maximumInterval - Self.minimumInterval) }
            self.pause = pause
            await pause.value
        }
    }

    /// Waits for GitHub's PRs after launch: the cached ones may be old, or unreadable to this build. Offline, they do.
    private func firstPoll() async {
        let deadline = Date.now.addingTimeInterval(20)
        while poller.lastRefreshed == nil, poller.lastError == nil, .now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    // MARK: - Actions

    /// The first read after launch or wake drains what queued meanwhile; later ones long-poll for what comes next.
    private func runActions() async {
        var draining = true
        var failures = 0
        while !Task.isCancelled, let channel {
            do {
                let pending = try await channel.pendingActions(wait: draining ? 0 : Self.longPoll)
                actionsError = nil
                failures = 0
                let (ran, noted) = await run(pending, on: channel)
                if ran > 0 { publishSoon() }
                // Live actions run while the phone watches; ones that waited for the Mac to wake are worth a ping.
                if draining, noted > 0 { PhoneAlerts.post(.queuedActionsRan(noted)) }
                draining = false
            } catch {
                guard !Task.isCancelled else { return }
                actionsError = error.userMessage
                failures += 1
                try? await Task.sleep(for: .seconds(min(5 * failures, 60)))
            }
        }
    }

    /// Runs each in order and posts its result; returns how many ran for the first time, and of those the user's own.
    private func run(
        _ pending: [(id: String, action: Result<RemoteAction, SealingError>)], on channel: SyncChannel
    ) async -> (ran: Int, noted: Int) {
        var ran = 0
        var noted = 0
        for (id, opened) in pending {
            guard case .success(let action) = opened else {
                // Not sealed with the key: never run, and answered so it leaves the queue.
                NSLog("LGTM: refused a phone action that isn't authentic (\(id))")
                try? await channel.reject(id)
                continue
            }
            let (result, ranNow) = await executor.run(action)
            if ranNow { ran += 1 }
            if ranNow, !action.isReadMark { noted += 1 }
            // A result that fails to post leaves the action pending; the next read posts the remembered one.
            try? await channel.post(result)
        }
        return (ran, noted)
    }
}
