import Foundation

/// Loads what the user is likely to open next, so opening it doesn't wait on GitHub.
@MainActor
final class ReviewPrefetcher {
    /// Set by the app and by an open window; tests and debug commands that only read lists fetch nothing ahead.
    var isOn = false
    private let prefetcher = ConversationPrefetcher()
    private let debouncer = Debouncer()
    /// The threads and selection last prefetched around.
    private var prefetchedInbox: [String]?
    /// How many of the user's own PRs keep their conversation ready.
    static let reviewLimit = 60
    /// The hub owns it and outlives it.
    private unowned let hub: ReviewHub
    private var store: AppStore { hub.store }
    private var navigation: ReviewNavigation { hub.navigation }

    init(hub: ReviewHub) {
        self.hub = hub
    }

    /// Gets ready what the user is likely to open next, with or without a window: it opens on what just notified them.
    func soon() {
        guard isOn else { return }
        debouncer.schedule { [weak self] in self?.prefetch() }
    }

    private func prefetch() {
        let list = store.inboxList
        hub.inboxThreads.keep(list)
        let selected = navigation.selectedInboxIDs.first
        // In the sidebar's order, so with nothing selected the first row comes first; the read ones it folds away go last.
        let places = Dictionary(
            navigation.inboxRowOrder(list, selected: Set(navigation.selectedInboxIDs)).enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let ordered = list.enumerated().sorted {
            (places[$0.element.id] ?? .max, $0.offset) < (places[$1.element.id] ?? .max, $1.offset)
        }.map(\.element)
        let rows = reviewRequests()
        prefetcher.prefetch(rows.notified + hub.inboxThreads.prefetchRequests(ordered, around: selected) + rows.others)
        let key = list.compactMap(\.detailsKey) + [selected ?? ""]
        if prefetchedInbox != key {
            prefetchedInbox = key
            inboxNeighbors()
        }
    }

    /// The sidebar's own PRs, and the drafts trials mirror: those with an unread notification, then the rest.
    private func reviewRequests() -> (notified: [ConversationPrefetcher.Request], others: [ConversationPrefetcher.Request]) {
        let sidebar = store.sidebar
        let unread = store.inboxFolding.unreadRows
        var notified: [ConversationPrefetcher.Request] = []
        var others: [ConversationPrefetcher.Request] = []
        for item in sidebar.groups.flatMap(\.items) + sidebar.loose where !store.isSnoozed(item.target) {
            if notified.count + others.count == Self.reviewLimit { break }
            let ref: PullRequestRef
            switch item {
            case .pullRequest(let pr): ref = pr.ref
            case .trial(let trial):
                guard let draft = trial.draftPullRequest else { continue }
                ref = draft
            }
            let listed = store.listedPR(.pullRequest(ref))
            let (updatedAt, status) = (listed?.updatedAt, listed?.status)
            let conversation = hub.model(for: item.target).conversation
            let request = ConversationPrefetcher.Request(
                ref, updatedAt: updatedAt, status: status, isCurrent: conversation.isCurrent(asOf: updatedAt, status: status)
            ) {
                await conversation.loadIfStale(ref, updatedAt: updatedAt, status: status)
            }
            if unread.contains(item.target) { notified.append(request) } else { others.append(request) }
        }
        return (notified, others)
    }

    /// Loads the reviews of the inbox PRs around the selected thread, so working down the inbox never waits on a diff;
    /// with none selected, the first one's.
    private func inboxNeighbors() {
        let selected = Set(navigation.selectedInboxIDs)
        guard selected.count <= 1 else { return }
        let list = store.inboxList
        let order = navigation.inboxRowOrder(list, selected: selected)
        guard !order.isEmpty else { return }
        let index = order.firstIndex(where: selected.contains) ?? 0
        let pullRequests = Dictionary(
            list.compactMap { item in InboxSubject(item).reviewTarget.map { (item.id, $0) } }, uniquingKeysWith: { first, _ in first })
        let below = order[index...].compactMap { pullRequests[$0] }.prefix(selected.isEmpty ? 1 : 3)
        let above = order[..<index].reversed().compactMap { pullRequests[$0] }.prefix(1)
        for target in below + above {
            hub.used(target)
            let model = hub.model(for: target)
            if model.diff == nil, model.errorMessage == nil, !model.isLoading {
                Task { await GitHubWork.$purpose.withValue(.prefetch) { await model.loadOrRefresh() } }
            }
        }
    }

    /// Loads the diffs either side of the selected one ahead of time, so stepping through the sidebar never waits.
    func neighbors() {
        let list = navigation.sidebarOrder
        guard let selection = navigation.selection, let index = list.firstIndex(of: selection) else { return }
        for neighbour in [index + 1, index - 1] where list.indices.contains(neighbour) {
            hub.used(list[neighbour])
            let model = hub.model(for: list[neighbour])
            if model.diff == nil, model.errorMessage == nil {
                Task { await GitHubWork.$purpose.withValue(.prefetch) { await model.loadOrRefresh() } }
            }
        }
    }
}
