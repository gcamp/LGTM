import AppKit
import Observation

/// Polls GitHub for the user's open PRs, publishes them to AppStore and notifies on section changes.
@MainActor
@Observable
final class PRPoller {
    private(set) var lastRefreshed: Date?
    private(set) var isRefreshing = false

    /// Called after each successful poll, e.g. to look up the sessions behind new PRs.
    @ObservationIgnored var onRefreshed: (@MainActor () -> Void)?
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
            let fetched = try await GitHubClient.fetchOpenPRs()
            let handled = HandledReviews.apply(to: fetched)
            notifyTransitions(in: handled.prs, reopened: handled.reopened)
            store.remotePRs = handled.prs.filter { !store.mergedPRs.contains($0.id) }
            store.lastError = nil
            lastRefreshed = .now
            onRefreshed?()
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

    /// `reopened` PRs were handled until a newer changes-requested review arrived, so they notify again. Snoozed PRs stay quiet.
    private func notifyTransitions(in prs: [RemotePR], reopened: Set<RemotePR.ID>) {
        defer { previousSections = Dictionary(uniqueKeysWithValues: prs.map { ($0.id, $0.section) }) }
        guard let previousSections else { return }
        for pr in prs where !pr.handled && !store.isSnoozed(pr.target) {
            let wasReopened = pr.section == .changesRequested && reopened.contains(pr.id)
            guard previousSections[pr.id] != pr.section || wasReopened,
                  let kind = Self.notificationKind(for: pr.section) else { continue }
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
            let fetched = try await GitHubClient.fetchOpenPRs()
            let prs = HandledReviews.reconcile(fetched, records: HandledReviews.load()).prs
            for section in PRSection.allCases {
                let matching = prs.filter { $0.section == section }
                print("\(section.title): \(matching.count)")
                for pr in matching {
                    print("  \(pr.repo)#\(pr.number)\(pr.hasConflicts ? " [conflicts]" : "")\(dumpDetail(pr)) \(pr.title)")
                }
            }
            exit(0)
        } catch {
            print("error: \(GitHubClient.describe(error))")
            exit(1)
        }
    }

    private static func dumpDetail(_ pr: RemotePR) -> String {
        guard pr.section == .changesRequested else { return "" }
        let requested = pr.changesRequestedAt?.ISO8601Format() ?? "-"
        return " [requested \(requested) head \(pr.headOid?.prefix(8) ?? "-")\(pr.handled ? " handled" : "")]"
    }
}
