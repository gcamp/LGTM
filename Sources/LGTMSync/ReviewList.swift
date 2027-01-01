import Foundation

/// The list's rules, for the Mac's sidebar and the phone's list: each brings its own rows and says what they are.

/// What folding needs to know of a row.
public struct ListedReview {
    public var key: String
    /// Someone else has the next move, so it folds away until a status is chosen.
    public var isWaiting: Bool
    public var isSnoozed: Bool
    /// Snoozed only until others of its group merge, so it stays with them.
    public var isSnoozedOnGroup: Bool

    public init(key: String, isWaiting: Bool, isSnoozed: Bool, isSnoozedOnGroup: Bool) {
        self.key = key
        self.isWaiting = isWaiting
        self.isSnoozed = isSnoozed
        self.isSnoozedOnGroup = isSnoozedOnGroup
    }
}

/// A section's rows split into those the user can act on and those folded away: waiting on others, or snoozed.
public struct ReviewFold<Item> {
    public var visible: [Item] = []
    public var waiting: [Item] = []
    public var snoozed: [Item] = []
    /// The rows that show first: the visible ones, and those folded whose group has one, since it ships as one.
    public var top: [Item] = []
    /// The waiting and snoozed ones together, in the list's order.
    public var folded: [Item] = []

    /// Choosing a status shows its waiting matches. It shows snoozed ones too, unless `keepsSnoozesApart`, when only
    /// choosing Snoozed does.
    public init(
        _ items: [Item], groups: [ReviewGroup], filter: SidebarFilter, keepsSnoozesApart: Bool, review: (Item) -> ListedReview
    ) {
        let rows = items.map { (item: $0, review: review($0)) }
        let showsSnoozed = keepsSnoozesApart ? filter.statuses.contains(.snoozed) : filter.revealsWaiting
        var shown: [String] = [], waiting: [String] = [], snoozed: [String] = [], snoozedOnGroup: [String] = []
        for (item, review) in rows {
            if review.isSnoozed && !showsSnoozed {
                snoozed.append(review.key)
                if review.isSnoozedOnGroup { snoozedOnGroup.append(review.key) }
            } else if review.isWaiting && !filter.revealsWaiting {
                waiting.append(review.key)
            } else {
                shown.append(review.key)
                visible.append(item)
            }
        }
        let companions = ReviewGroup.companions(of: shown, among: waiting + snoozedOnGroup, groups: groups)
        // With the whole group waiting, those snoozed on it wait beside it.
        let allWaiting = Set(waiting).subtracting(companions)
        let besides = ReviewGroup.companions(of: Array(allWaiting), among: snoozedOnGroup, groups: groups)
        let waitingKeys = allWaiting.union(besides).subtracting(companions)
        let snoozedKeys = Set(snoozed).subtracting(companions).subtracting(waitingKeys)
        for (item, review) in rows {
            if waitingKeys.contains(review.key) {
                self.waiting.append(item)
                folded.append(item)
            } else if snoozedKeys.contains(review.key) {
                self.snoozed.append(item)
                folded.append(item)
            } else {
                top.append(item)
            }
        }
    }
}

/// The projects listed, and the snoozed ones behind a toggle below them. A search or choosing Snoozed lists them all.
public struct ProjectFold<Project> {
    public var listed: [Project] = []
    public var snoozed: [Project] = []

    public init(_ projects: [Project], filter: SidebarFilter, isSearching: Bool, isSnoozed: (Project) -> Bool) {
        let folds = !isSearching && !filter.statuses.contains(.snoozed)
        for project in projects {
            if folds && isSnoozed(project) { snoozed.append(project) } else { listed.append(project) }
        }
    }

    public static func toggleTitle(count: Int, isExpanded: Bool) -> String {
        "\(isExpanded ? "Hide" : "Show") \(count) snoozed \(count == 1 ? "project" : "projects")"
    }
}

extension SidebarFilter {
    /// An unread GitHub notification keeps its row, whatever the filter.
    public func keeps(_ statuses: Set<SidebarStatus>, priority: TrialPriority?, isNotified: Bool) -> Bool {
        !isActive || isNotified || matches(statuses, priority: priority)
    }

    /// Whether a project shows, once its items are filtered.
    public func keepsSection(isEmpty: Bool, isDone: Bool) -> Bool {
        !isActive || !isEmpty || (showsDoneProjects && isDone)
    }

    /// Only Unread narrows the inbox.
    public func keepsThread(isUnread: Bool) -> Bool { isUnread || !statuses.contains(.unread) }
}

/// Where a row or a project sorts.
public struct ListPlace {
    var rank: Int
    var date: Date
    var name: String

    /// `priorities` are the row's own or a project's items', whose most urgent counts; none sorts last.
    public init(priorities: some Sequence<TrialPriority?>, date: Date, name: String = "") {
        rank = priorities.compactMap { $0?.rank }.min() ?? .max
        self.date = date
        self.name = name
    }
}

extension SidebarSort {
    /// Newest first, or the most urgent and then newest.
    public func puts(_ place: ListPlace, before other: ListPlace) -> Bool {
        if self == .priority, place.rank != other.rank { return place.rank < other.rank }
        return (place.date, place.name) > (other.date, other.name)
    }

    /// Sorted, with each stack's reviews together where its first one sits. `stack` is nil for a review in none.
    public func arrange<Item>(
        _ items: [Item], place: (Item) -> ListPlace, stack: (Item) -> (stack: String, position: Int)?
    ) -> [Item] {
        let sorted = items.map { (item: $0, place: place($0)) }.sorted { puts($0.place, before: $1.place) }
        return StackSlot.keepingTogether(sorted.map(\.item), place: stack)
    }
}

extension SidebarSearch {
    /// A section's rows a search leaves, or nil to hide it. A project or group whose name matches shows all its reviews.
    public func rows<Item>(
        _ items: [Item], project: String?, groups: [ReviewGroup], key: (Item) -> String, fields: (Item) -> [String]
    ) -> [Item]? {
        if !isActive || project.map({ matches([$0]) }) == true { return items }
        let named = Set(groups.filter { matches([$0.name]) }.flatMap(\.members))
        let found = items.filter { named.contains(key($0)) || matches(fields($0)) }
        return found.isEmpty ? nil : found
    }
}

/// How many rows carry each status and priority, for the filter's buttons and menu.
public struct SidebarStatusCounts: Equatable, Sendable {
    public var byStatus: [SidebarStatus: Int] = [:]
    public var byPriority: [TrialPriority: Int] = [:]
    public var needsMe = 0
    public var needsMeNow = 0

    /// `unreadInbox` adds the inbox's unread threads to the rows' Unread count.
    public init(_ statuses: some Collection<Set<SidebarStatus>>, priorities: [TrialPriority] = [], unreadInbox: Int = 0) {
        for priority in priorities { byPriority[priority, default: 0] += 1 }
        for set in statuses {
            for status in set { byStatus[status, default: 0] += 1 }
            if !set.isDisjoint(with: SidebarStatus.needsMe) { needsMe += 1 }
            if !set.isDisjoint(with: SidebarStatus.needsMeNow) { needsMeNow += 1 }
        }
        if unreadInbox > 0 { byStatus[.unread, default: 0] += unreadInbox }
    }

    /// Nil for All, which has no count.
    public subscript(preset: FilterPreset) -> Int? {
        switch preset {
        case .all: nil
        case .needsMe: needsMe
        case .needsMeNow: needsMeNow
        case .unread: byStatus[.unread] ?? 0
        }
    }
}

/// The inbox's rows: threads Claude is working on, then unread ones, then the read ones behind a toggle.
public struct InboxThreadRows<Thread: Identifiable> {
    public var shown: [Thread] = []
    public var read: [Thread] = []

    public init(_ threads: [Thread], isActive: (Thread) -> Bool, isUnread: (Thread) -> Bool) {
        var active: [Thread] = []
        for thread in threads {
            if isActive(thread) {
                active.append(thread)
            } else if isUnread(thread) {
                shown.append(thread)
            } else {
                read.append(thread)
            }
        }
        shown = active + shown
    }

    public func order(showsRead: Bool) -> [Thread.ID] { (shown + (showsRead ? read : [])).map(\.id) }
}
