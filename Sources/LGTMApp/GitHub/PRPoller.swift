import AppKit
import Observation

/// Polls GitHub for the user's open PRs, publishes them to AppStore and notifies on section changes.
@MainActor
@Observable
final class PRPoller {
    private(set) var lastRefreshed: Date?
    private(set) var isRefreshing = false
    /// Why the last poll failed; the next successful one clears it.
    private(set) var lastError: String?

    /// Called after each successful poll, e.g. to look up the sessions behind new PRs.
    @ObservationIgnored var onRefreshed: (@MainActor () -> Void)?
    @ObservationIgnored var onLeftOpenList: (@MainActor ([RemotePR]) -> Void)?
    @ObservationIgnored private let store: AppStore
    @ObservationIgnored private var loop: Task<Void, Never>?
    /// Sections from the previous successful poll; nil until the first one, so launch doesn't notify.
    @ObservationIgnored private var previousSections: [RemotePR.ID: PRSection]?

    init(store: AppStore) {
        self.store = store
    }

    func start() {
        guard loop == nil else { return }
        showCachedPRs()
        loop = Task { await self.run() }
    }

    /// Until the first poll answers, which takes seconds, the PRs the last one returned.
    private func showCachedPRs() {
        guard store.remotePRs.isEmpty, let cached = LaunchCache.load([RemotePR].self, from: LaunchCache.openPullRequests) else { return }
        let handled = HandledReviews.reconcile(cached, records: HandledReviews.load()).prs
        store.remotePRs = MyTurnMarks.reconcile(handled, records: MyTurnMarks.load(), verdicts: MyTurnMarks.loadVerdicts()).prs
        store.hasReadPullRequests = true
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let fetched = try await GitHubWork.$surface.withValue(.pullRequests) { try await GitHubClient.fetchOpenPRs() }
            LaunchCache.save(fetched, as: LaunchCache.openPullRequests)
            let handled = HandledReviews.apply(to: fetched)
            notifyTransitions(in: handled.prs, reopened: handled.reopened)
            let open = MyTurnMarks.apply(to: handled.prs).prs.filter { !store.mergedPRs.contains($0.id) }
            let previous = store.remotePRs
            store.remotePRs = store.overlayingFreshConversations(store.overlayingPublished(open))
            if !store.hasReadPullRequests { store.hasReadPullRequests = true }
            let remaining = Set(store.remotePRs.map(\.id)).union(store.mergedPRs)
            onLeftOpenList?(previous.filter { !remaining.contains($0.id) })
            lastError = nil
            lastRefreshed = .now
            onRefreshed?()
        } catch {
            lastError = error.userMessage
        }
    }

    private func run() async {
        while !Task.isCancelled {
            await GitHubWork.$purpose.withValue(.poll) { await refresh() }
            try? await Task.sleep(for: .seconds(Preferences.pollInterval))
        }
    }

    /// `reopened` PRs were handled until a newer changes-requested review arrived, so they notify again. Snoozed PRs stay quiet.
    private func notifyTransitions(in prs: [RemotePR], reopened: Set<RemotePR.ID>) {
        defer { previousSections = Dictionary(prs.map { ($0.id, $0.section) }, uniquingKeysWith: { first, _ in first }) }
        guard let previousSections else { return }
        for pr in prs where !pr.handled && !store.isSnoozed(pr.target) {
            let wasReopened = pr.section == .changesRequested && reopened.contains(pr.id)
            guard previousSections[pr.id] != pr.section || wasReopened,
                  let kind = Self.notificationKind(for: pr.section) else { continue }
            Notifier.post(title: "\(kind.label): \(pr.repo)#\(pr.number)", body: pr.title, url: pr.url, kind: kind)
            if kind == .ciFailed { PhoneAlerts.post(.ciFailed(on: pr.ref.label, review: pr.target.storageKey)) }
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
}
