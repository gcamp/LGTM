import Foundation
import LGTMSync
import Observation

/// A sidebar row: a review, a project's or group's header, which shows its page, or an inbox notification.
enum SidebarSelection: Hashable, Codable {
    case review(ReviewTarget)
    case project(ProjectID)
    case group(ReviewGroup.ID)
    case inbox(InboxItem.ID)

    var reviewTarget: ReviewTarget? {
        if case .review(let target) = self { return target }
        return nil
    }
}

/// An inbox thread to show as a page in the main window; `serial` tells opening it again apart.
struct InboxOpening: Equatable {
    var id: InboxItem.ID
    var serial: Int
}

/// What the main window's sidebar has selected, and how that moves as rows come and go.
@MainActor
@Observable
final class ReviewNavigation {
    var selectedItems: Set<SidebarSelection> = [] {
        didSet {
            if !selectedItems.isEmpty { selectsFirstReview = false }
            onShow?(shownTargets)
        }
    }
    /// Only a launch opens on the first review; after that, a selection that empties stays empty.
    @ObservationIgnored private var selectsFirstReview = true
    private(set) var inboxOpening: InboxOpening?
    /// What the sidebar's search field holds; this launch only.
    var sidebarQuery = ""
    /// Bumped by Search Sidebar (⇧⌘F) to put focus in the sidebar's search field.
    private(set) var sidebarSearchRequest = 0
    /// The review rows the sidebar shows, in its order, for Next/Previous Review.
    @ObservationIgnored var sidebarOrder: [ReviewTarget] = []
    /// The inbox before its latest change, to select a removed notification's neighbour.
    @ObservationIgnored private var lastInbox: [InboxItem] = []
    /// Last run's selection, until its row shows up, the user picks another, or launch is long past.
    @ObservationIgnored private var selectionToRestore = LastSelection.load()
    @ObservationIgnored private let restoreDeadline = Date.now.addingTimeInterval(30)
    /// A deep link's row not listed yet, such as a trial registered a moment ago, and when to give up on it.
    @ObservationIgnored private var pendingLink: (item: SidebarSelection, deadline: Date)?
    /// Told the reviews on screen, whose diffs then stay loaded.
    @ObservationIgnored var onShow: (([ReviewTarget]) -> Void)?
    /// The threads Claude is working on, which the inbox lists first.
    @ObservationIgnored var claudeActiveInbox: (([InboxItem]) -> Set<InboxItem.ID>)?
    @ObservationIgnored private let store: AppStore

    init(store: AppStore) {
        self.store = store
    }

    func focusSidebarSearch() {
        sidebarSearchRequest += 1
    }

    /// The selected review when exactly one row is selected and it is a review.
    var selection: ReviewTarget? {
        get {
            guard selectedItems.count == 1, case .review(let target)? = selectedItems.first else { return nil }
            return target
        }
        set { selectedItems = newValue.map { [.review($0)] } ?? [] }
    }

    var selectedProject: ProjectID? {
        get {
            guard selectedItems.count == 1, case .project(let id)? = selectedItems.first else { return nil }
            return id
        }
        set { selectedItems = newValue.map { [.project($0)] } ?? [] }
    }

    var selectedGroup: ReviewGroup.ID? {
        guard selectedItems.count == 1, case .group(let id)? = selectedItems.first else { return nil }
        return id
    }

    /// Selected inbox notifications, when only notifications are selected.
    var selectedInboxIDs: [InboxItem.ID] {
        let ids = selectedItems.compactMap { item -> InboxItem.ID? in
            if case .inbox(let id) = item { return id }
            return nil
        }
        return ids.count == selectedItems.count ? ids : []
    }

    /// A PR opened from History, which stays selected though no sidebar row lists it.
    @ObservationIgnored private var visited: ReviewTarget?

    func visit(_ target: ReviewTarget) {
        visited = target
        selection = target
    }

    /// Selects the thread and shows its page in the main window, which marks it read.
    func openInbox(_ id: InboxItem.ID) {
        selectedItems = [.inbox(id)]
        inboxOpening = InboxOpening(id: id, serial: (inboxOpening?.serial ?? 0) + 1)
    }

    /// Every review in sidebar order, collapsed projects included.
    var targets: [ReviewTarget] {
        let sidebar = store.sidebar
        return (sidebar.groups.flatMap(\.items) + sidebar.loose).map(\.target)
    }

    /// The reviews on screen: the selected row's, or the selected inbox threads' PRs.
    var shownTargets: [ReviewTarget] {
        if let selection { return [selection] }
        let ids = Set(selectedInboxIDs)
        return store.inbox.filter { ids.contains($0.id) }.compactMap { InboxSubject($0).reviewTarget }
    }

    /// The project holding the selected review, for the header link, the inspector and "Show Project Notes".
    var selectedReviewProject: Project? {
        selection.flatMap(store.project(for:))
    }

    /// Selects the PR's review when the sidebar lists it.
    func selectListed(_ ref: PullRequestRef) -> Bool {
        guard store.listedPR(.pullRequest(ref)) != nil else { return false }
        selection = .pullRequest(ref)
        return true
    }

    /// A review picked from a stack's menu, by its `ReviewTarget.storageKey`.
    func selectListed(key: String) {
        if let item = store.sidebar.items.first(where: { $0.target.storageKey == key }) { selection = item.target }
    }

    /// Selects the row now, or once it is listed if it shows up within a minute.
    func open(_ item: SidebarSelection) {
        selectionToRestore = nil
        if isListed(item, reviews: Set(targets), projects: Set(store.projects.map(\.id))) {
            pendingLink = nil
            selectedItems = [item]
        } else {
            pendingLink = (item, Date.now.addingTimeInterval(60))
        }
    }

    func showProject(of target: ReviewTarget) {
        if let id = store.project(for: target)?.id { selectedProject = id }
    }

    private func isListed(_ item: SidebarSelection, reviews: Set<ReviewTarget>, projects: Set<ProjectID>) -> Bool {
        switch item {
        case .review(let target): reviews.contains(target)
        case .project(let id): projects.contains(id)
        case .group(let id): store.sidebar.reviewGroup(id) != nil
        case .inbox: false
        }
    }

    /// Every review that can stay selected: the listed ones and the one opened from History.
    func selectable() -> Set<ReviewTarget> {
        if let visited, !selectedItems.contains(.review(visited)) { self.visited = nil }
        return Set(targets).union(visited.map { [$0] } ?? [])
    }

    /// Moves the selection off rows that are gone, and onto the one a link or the last launch asked for.
    func rowsChanged() {
        let current = selectable()
        let projects = Set(store.projects.map(\.id))
        let list = store.inboxList
        let inbox = Set(list.map(\.id))
        let folding = store.inboxFolding
        let selectedInbox = Set(selectedInboxIDs)
        let gone = selectedInbox.subtracting(inbox)
        // The neighbour as the sidebar showed it, never a thread the filter or the footer hides.
        let nextInbox = InboxRows.successor(of: gone, in: inboxRowOrder(lastInbox, selected: selectedInbox), listed: inbox)
        defer { lastInbox = list }
        // A selected thread whose PR got a row hands the selection to that row.
        selectedItems = Set(selectedItems.compactMap { item in
            switch item {
            case .review(let target): current.contains(target) ? item : nil
            case .project(let id): projects.contains(id) ? item : nil
            case .group(let id): store.sidebar.reviewGroup(id) != nil ? item : nil
            case .inbox(let id):
                inbox.contains(id) ? item : folding.row(of: id).flatMap { current.contains($0) ? .review($0) : nil }
            }
        })
        if let link = pendingLink {
            if Date.now > link.deadline {
                pendingLink = nil
            } else if isListed(link.item, reviews: current, projects: projects) {
                pendingLink = nil
                selectedItems = [link.item]
                return
            }
        }
        if let restoring = selectionToRestore {
            if !selectedItems.isEmpty || Date.now > restoreDeadline {
                selectionToRestore = nil
            } else if isListed(restoring, reviews: current, projects: projects) {
                selectionToRestore = nil
                selectedItems = [restoring]
                return
            }
        }
        guard selectedItems.isEmpty else { return }
        // A notification marked done hands the selection to the next one, so ⇧⌘D can work down the inbox.
        if let next = nextInbox {
            selectedItems = [.inbox(next)]
        } else if selectsFirstReview {
            selection = targets.first { !store.isSnoozed($0) } ?? targets.first
        }
    }

    /// Whether a selected thread left the inbox. The selection then moves at once: a view update in between would tear the
    /// review pane and its toolbar down for "Not in the inbox anymore", then build them again for the next thread.
    var hasGoneThreads: Bool {
        let selected = selectedInboxIDs
        guard !selected.isEmpty else { return false }
        let listed = Set(store.inboxList.map(\.id))
        return !selected.allSatisfy(listed.contains)
    }

    /// Keeps `lastInbox` current when threads are only read, so one that folded away can't take the selection.
    func noteInbox() {
        lastInbox = store.inboxList
    }

    /// Selects the neighbour of a review about to leave the list.
    func leave(_ target: ReviewTarget) {
        let list = targets
        guard selection == target, let index = list.firstIndex(of: target) else { return }
        let remaining = list.filter { $0 != target }
        selection = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)]
    }

    /// The inbox's rows in the order the sidebar lists them.
    func inboxRowOrder(_ items: [InboxItem], selected: Set<InboxItem.ID>) -> [InboxItem.ID] {
        let search = SidebarSearch(sidebarQuery)
        let filter = SidebarFilter(rawValue: UserDefaults.standard.string(forKey: SidebarFilter.storageKey) ?? "")
        let selected = selected.union(store.unreadReplyInbox(items))
        let items = filter.inbox(items, selected: selected)
        if search.isActive { return items.filter(search.matches).map(\.id) }
        let showsRead = UserDefaults.standard.bool(forKey: InboxRows.showsReadKey)
        return InboxRows(items, selected: selected, active: claudeActiveInbox?(items) ?? []).order(showsRead: showsRead)
    }

    func inSidebarOrder(_ targets: [ReviewTarget]) -> [ReviewTarget] {
        let order = sidebarOrder
        return targets.sorted { (order.firstIndex(of: $0) ?? .max) < (order.firstIndex(of: $1) ?? .max) }
    }

    /// Steps through the reviews, or through the inbox and opening each thread when one is selected.
    func selectReview(offset: Int) {
        let selected = selectedInboxIDs
        if selected.count == 1 {
            let order = inboxRowOrder(store.inboxList, selected: Set(selected))
            guard let index = order.firstIndex(of: selected[0]) else { return }
            let next = order[min(max(index + offset, 0), order.count - 1)]
            if next != selected[0] { openInbox(next) }
            return
        }
        let list = sidebarOrder
        guard !list.isEmpty else { return }
        guard let selection, let index = list.firstIndex(of: selection) else {
            self.selection = offset > 0 ? list.first : list.last
            return
        }
        self.selection = list[min(max(index + offset, 0), list.count - 1)]
    }
}

extension AppStore {
    func hasUnreadReplies(_ target: ReviewTarget) -> Bool { replyStore.unreadCount(for: target) > 0 }

    /// Keep unread Claude replies visible independently of GitHub's notification state.
    func unreadReplyInbox(_ items: [InboxItem]) -> Set<InboxItem.ID> {
        Set(items.compactMap { item in
            guard let target = InboxSubject(item).reviewTarget, hasUnreadReplies(target) else { return nil }
            return item.id
        })
    }
}
