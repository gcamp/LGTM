import AppKit
import Observation

/// Polls GitHub for the user's open PRs, publishes them to AppStore and notifies on section changes.
@MainActor
@Observable
final class PRPoller {
    private(set) var lastRefreshed: Date?
    private(set) var isRefreshing = false

    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// Sections from the previous successful poll; nil until the first one, so launch doesn't notify.
    @ObservationIgnored private var previousSections: [RemotePR.ID: PRSection]?

    init(store: AppStore) {
        self.store = store
    }

    func start() {
        guard loop == nil else { return }
        if ProcessInfo.processInfo.environment["PRDESK_DUMP"] == "1" {
            loop = Task { await Self.dumpAndExit() }
            return
        }
        loop = Task { await self.run() }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let prs = try await GitHubClient.fetchOpenPRs()
            notifyTransitions(in: prs)
            store.remotePRs = prs
            store.lastError = nil
            lastRefreshed = .now
        } catch {
            store.lastError = GitHubClient.describe(error)
        }
    }

    private func run() async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: .seconds(Preferences.pollInterval))
        }
    }

    private func notifyTransitions(in prs: [RemotePR]) {
        defer { previousSections = Dictionary(uniqueKeysWithValues: prs.map { ($0.id, $0.section) }) }
        guard let previousSections else { return }
        for pr in prs where previousSections[pr.id] != pr.section {
            guard let kind = Self.notificationKind(for: pr.section) else { continue }
            Notifier.post(title: "\(kind.label): \(pr.repo)#\(pr.number)", body: pr.title, url: pr.url, kind: kind)
        }
    }

    private static func notificationKind(for section: PRSection) -> Notifier.Kind? {
        switch section {
        case .ciFailing: .ciFailed
        case .changesRequested: .changesRequested
        case .readyToMerge: .readyToMerge
        case .draft, .awaitingReview: nil
        }
    }

    /// Debug path: PRDESK_DUMP=1 prints the classified PRs and exits.
    private static func dumpAndExit() async {
        do {
            let prs = try await GitHubClient.fetchOpenPRs()
            for section in PRSection.allCases {
                let matching = prs.filter { $0.section == section }
                print("\(section.title): \(matching.count)")
                for pr in matching {
                    print("  \(pr.repo)#\(pr.number)\(pr.hasConflicts ? " [conflicts]" : "") \(pr.title)")
                }
            }
            exit(0)
        } catch {
            print("error: \(GitHubClient.describe(error))")
            exit(1)
        }
    }
}
