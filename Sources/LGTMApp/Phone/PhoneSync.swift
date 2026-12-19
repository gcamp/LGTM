import AppKit
import Observation

/// Keeps the phone's copy current while the Mac is awake. Does nothing until the user pairs a phone.
@MainActor
@Observable
final class PhoneSync {
    private(set) var pairing: Pairing?
    private(set) var lastPublished: Date?
    private(set) var publishError: String?

    /// The least time between two publishes, however often something asks for one.
    static let minimumInterval: Duration = .seconds(15)
    /// Publishes at least this often while awake, to pick up what nothing announces (inbox, snoozes waking).
    static let maximumInterval: Duration = .seconds(120)

    @ObservationIgnored private let pairingStore: PhonePairingStore
    @ObservationIgnored private let publisher: RemotePublisher
    @ObservationIgnored private var publishLoop: Task<Void, Never>?
    @ObservationIgnored private var pause: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var asleep = false
    @ObservationIgnored private var wantsPublish = false
    @ObservationIgnored private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    init(store: AppStore, hub: ReviewHub, quickActions: QuickActionRunner, pairingStore: PhonePairingStore = .live) {
        self.pairingStore = pairingStore
        publisher = RemotePublisher(store: store, hub: hub, quickActions: quickActions)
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
        resume()
    }

    /// Pairs with a new key, replacing any phone paired before.
    func pair(relay: URL) throws {
        suspend()
        pairing = try pairingStore.pair(relay: relay)
        publisher.reset()
        lastPublished = nil
        publishError = nil
        resume()
    }

    func unpair() {
        suspend()
        pairingStore.unpair()
        pairing = nil
        lastPublished = nil
        publishError = nil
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
        guard pairing != nil, !asleep, publishLoop == nil else { return }
        publishLoop = Task { await self.runPublishing() }
    }

    private func suspend() {
        publishLoop?.cancel()
        publishLoop = nil
        pause?.cancel()
    }

    private func runPublishing() async {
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
}
