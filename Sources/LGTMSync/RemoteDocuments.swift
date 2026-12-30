import Foundation

/// What a phone action or list row is about, the way the Mac names it.
public enum RemoteTarget: Codable, Hashable, Sendable {
    case trial(String)
    case pullRequest(repo: String, number: Int)

    /// "owner/name#12", or the trial's id.
    public var label: String {
        switch self {
        case .trial(let id): id
        case .pullRequest(let repo, let number): "\(repo)#\(number)"
        }
    }
}

/// A document on the relay: its id there and the hash of the plaintext the Mac sealed.
public struct DocumentRef: Codable, Hashable, Sendable {
    public var id: String
    public var hash: String

    public init(id: String, hash: String) {
        self.id = id
        self.hash = hash
    }
}

public enum DocumentID {
    public static let index = "index"

    /// A review's document, named by the key the Mac stores the review under (letters, digits, `_`, `-`, `.`).
    public static func review(_ key: String) -> String { "review." + safe(key) }

    /// The people a repo's reviews can be asked of.
    public static func people(_ repo: String) -> String { "people." + safe(repo.lowercased()) }

    private static func safe(_ key: String) -> String {
        String(String(key.unicodeScalars.map { scalar in
            scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || "_-.".unicodeScalars.contains(scalar))
                ? Character(scalar) : "-"
        }).prefix(180))
    }
}

/// The phone's home screen: what needs the user, grouped as the Mac's sidebar groups it, and the unread inbox.
public struct RemoteIndex: Codable, Hashable, Sendable {
    /// Reviews of one section that ship together; its members are item keys.
    public struct Group: Codable, Hashable, Sendable, Identifiable {
        public var group: ReviewGroup
        /// Nil for one made on the phone, until the Mac publishes it.
        public var progress: ShipProgress?
        /// The keys of the members Smart Deploy would take. Nil until the Mac says, and from one that has no Smart Deploy.
        public var deployable: [String]?
        /// Deploying one alone is plain Deploy.
        public var canDeploy: Bool { (deployable?.count ?? 0) > 1 }
        public var id: ReviewGroup.ID { group.id }

        public init(group: ReviewGroup, progress: ShipProgress?, deployable: [String]? = nil) {
            self.group = group
            self.progress = progress
            self.deployable = deployable
        }
    }

    public struct Section: Codable, Hashable, Sendable, Identifiable {
        public var title: String
        public var items: [Item]
        /// Nil for loose reviews and sections published before phone sorting.
        public var lastActivity: Date?
        public var projectID: String?
        public var archived: Bool?
        /// Nothing is left in the project, which gets a green checkmark. Nil from an older Mac.
        public var isDone: Bool?
        /// Nil from a Mac without groups, which would refuse to edit them.
        public var groups: [Group]?
        /// The repos the project touches, for a new thread. Nil for loose reviews and from a Mac that can't start one.
        public var checkouts: [Checkout]?
        public var id: String { projectID.map { "project:" + $0 } ?? title }

        private var priorityRank: Int { items.compactMap { $0.priority?.rank }.min() ?? Int.max }

        fileprivate func precedes(_ other: Section, by sort: SidebarSort) -> Bool {
            guard let lastActivity else { return false }
            guard let otherActivity = other.lastActivity else { return true }
            if sort == .priority, priorityRank != other.priorityRank { return priorityRank < other.priorityRank }
            return (lastActivity, title) > (otherActivity, other.title)
        }

        public init(title: String, items: [Item], lastActivity: Date? = nil) {
            self.lastActivity = lastActivity
            self.title = title
            self.items = items
        }

        public struct Rows {
            public var visible: [Item] = []
            public var waiting: [Item] = []
            public var snoozed: [Item] = []
            /// The rows that show first: the visible ones, and those waiting whose group has one, since it ships as one.
            public var top: [Item] = []
        }

        public typealias ListRow = ReviewListRow<Item>

        /// The same three lists with each group's reviews under it.
        public func listRows(_ rows: Rows) -> (top: [ListRow], waiting: [ListRow], snoozed: [ListRow]) {
            let lists = ReviewGroup.rows([rows.top, rows.waiting, rows.snoozed], groups: (groups ?? []).map(\.group)) { $0.key }
            return (lists[0], lists[1], lists[2])
        }

        /// The group holding the review, if any.
        public func group(of item: Item) -> Group? {
            groups?.first { $0.group.members.contains(item.key) }
        }

        /// A status filter reveals waiting matches, but only choosing Snoozed reveals snoozes.
        /// Keep the groups independent so expanding waiting reviews never uncovers snoozes.
        public func rows(for filter: SidebarFilter) -> Rows {
            var rows = Rows()
            for item in items {
                if !filter.statuses.contains(.snoozed) && (item.isSnoozed || item.statusNames.contains(SidebarStatus.snoozed.rawValue)) {
                    rows.snoozed.append(item)
                } else if !filter.revealsWaiting && item.isWaiting {
                    rows.waiting.append(item)
                } else {
                    rows.visible.append(item)
                }
            }
            let groups = (groups ?? []).map(\.group)
            let snoozedOnGroup = rows.snoozed.filter { $0.isSnoozedOnGroup == true }.map(\.key)
            let companions = ReviewGroup.companions(
                of: rows.visible.map(\.key), among: rows.waiting.map(\.key) + snoozedOnGroup, groups: groups)
            rows.waiting.removeAll { companions.contains($0.key) }
            // With the whole group waiting, they wait beside it.
            let waiting = Set(rows.waiting.map(\.key))
                .union(ReviewGroup.companions(of: rows.waiting.map(\.key), among: snoozedOnGroup, groups: groups))
            rows.waiting = items.filter { waiting.contains($0.key) && !companions.contains($0.key) }
            rows.snoozed.removeAll { companions.contains($0.key) || waiting.contains($0.key) }
            let folded = Set((rows.waiting + rows.snoozed).map(\.key))
            rows.top = items.filter { !folded.contains($0.key) }
            return rows
        }
    }

    /// What the phone may queue on a review; the Mac checks again when it runs the action.
    public struct Abilities: Codable, Hashable, Sendable {
        public var approve = false
        public var merge = false
        public var autoMerge = false
        /// Nil when the review has no changes-requested state to mark; else whether it is marked.
        public var handled: Bool?
        /// Nil when the review isn't awaiting review; else whether it is the user's turn. Nil from an older Mac.
        public var myTurn: Bool?
        public var sendToGitHub = false
        public var quickActions: [QuickActionOption] = []
        /// The Mac's action bar would suggest Deploy: approved, CI passing, no conflicts.
        public var deploy = false
        /// A trial or draft the Mac's Publish button would push and open, or mark ready.
        public var publish = false

        public init() {}

        private enum CodingKeys: String, CodingKey {
            case approve, merge, autoMerge, handled, myTurn, sendToGitHub, quickActions, deploy, publish
        }

        /// An older Mac's index has no `deploy` or `publish`; they read as false.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            approve = try container.decode(Bool.self, forKey: .approve)
            merge = try container.decode(Bool.self, forKey: .merge)
            autoMerge = try container.decode(Bool.self, forKey: .autoMerge)
            handled = try container.decodeIfPresent(Bool.self, forKey: .handled)
            myTurn = try container.decodeIfPresent(Bool.self, forKey: .myTurn)
            sendToGitHub = try container.decode(Bool.self, forKey: .sendToGitHub)
            quickActions = try container.decode([QuickActionOption].self, forKey: .quickActions)
            deploy = try container.decodeIfPresent(Bool.self, forKey: .deploy) ?? false
            publish = try container.decodeIfPresent(Bool.self, forKey: .publish) ?? false
        }
    }

    public struct QuickActionOption: Codable, Hashable, Sendable, Identifiable {
        public var id: String       // the Mac's `QuickAction` raw value
        public var title: String

        public init(id: String, title: String) {
            self.id = id
            self.title = title
        }
    }

    /// The T3 thread of the row's quick action, which the Mac's banner for it opens.
    public struct ActionThread: Codable, Hashable, Sendable {
        public var action: String       // the action's title
        public var thread: T3Thread

        public init(action: String, thread: T3Thread) {
            self.action = action
            self.thread = thread
        }
    }

    /// What a GitHub notification is about: its page, which names a comment if that was it, and when it happened.
    public struct Event: Codable, Hashable, Sendable {
        public var url: URL
        public var at: Date

        public init(url: URL, at: Date) {
            self.url = url
            self.at = at
        }
    }

    public struct Item: Codable, Hashable, Sendable, Identifiable {
        public var key: String          // the review's key on the Mac, used in `lgtm://review/<key>`
        public var target: RemoteTarget
        public var title: String
        public var subtitle: String     // "owner/repo#12" or the trial's branch
        public var searchFields: [String]?
        public var priority: TrialPriority?
        public var status: String?      // "CI failing", "Claude replied", …
        public var needsAttention: Bool
        public var snoozedUntil: Date?
        public var isSnoozed: Bool
        public var headSha: String?
        public var url: URL?
        public var updatedAt: Date
        public var document: DocumentRef?
        public var can: Abilities
        /// The Mac sidebar's statuses for the row, by `SidebarStatus` raw value; a name this build doesn't know is skipped.
        public var statusNames: [String]
        /// Claude replies the user hasn't read on the Mac.
        public var unreadReplies: Int
        /// An unread GitHub notification is about it, which no filter hides on the Mac.
        public var notified: Bool
        /// What those notifications say happened, newest first: "Review requested", "New activity", …
        public var notifications: [String]
        /// The newest of them, for the review to open at.
        public var event: Event?
        /// It woke from a snooze and the user hasn't looked at it since.
        public var backFromSnooze: Bool
        /// Folded into the Mac's "waiting on others" tail: a reviewer or Claude has the next move.
        public var isWaiting: Bool
        /// Snoozed only until others of its group merge, so it stays with them. Nil from an older Mac.
        public var isSnoozedOnGroup: Bool?
        /// Where it sits in its stack, and what every review of that stack shares. Nil from an older Mac.
        public var stack: StackSlot?
        public var stackKey: String?
        /// Nil without a quick action in T3, and from an older Mac.
        public var actionThread: ActionThread?
        public var id: String { key }

        public var statuses: Set<SidebarStatus> {
            get { Set(statusNames.compactMap(SidebarStatus.init(rawValue:))) }
            set { statusNames = Self.names(newValue) }
        }
        public var isUnread: Bool { statuses.contains(.unread) }

        /// What opening it on the Mac clears: Claude's unread replies, its notifications and the back-from-snooze dot.
        public mutating func markRead() {
            unreadReplies = 0
            notified = false
            notifications = []
            event = nil
            backFromSnooze = false
            statuses.remove(.unread)
        }

        public init(
            key: String, target: RemoteTarget, title: String, subtitle: String, status: String?, needsAttention: Bool,
            isSnoozed: Bool = false, snoozedUntil: Date? = nil, headSha: String?, url: URL?, updatedAt: Date,
            document: DocumentRef? = nil, can: Abilities = Abilities(), statuses: Set<SidebarStatus> = [], unreadReplies: Int = 0,
            notified: Bool = false, notifications: [String] = [], backFromSnooze: Bool = false, isWaiting: Bool = false
        ) {
            self.key = key
            self.target = target
            self.title = title
            self.subtitle = subtitle
            self.status = status
            self.needsAttention = needsAttention
            self.isSnoozed = isSnoozed
            self.snoozedUntil = snoozedUntil
            self.headSha = headSha
            self.url = url
            self.updatedAt = updatedAt
            self.document = document
            self.can = can
            statusNames = Self.names(statuses)
            self.unreadReplies = unreadReplies
            self.notified = notified
            self.notifications = notifications
            self.backFromSnooze = backFromSnooze
            self.isWaiting = isWaiting
        }

        private static func names(_ statuses: Set<SidebarStatus>) -> [String] {
            SidebarStatus.allCases.filter(statuses.contains).map(\.rawValue)
        }

        private enum CodingKeys: String, CodingKey {
            case key, target, title, subtitle, searchFields, priority, status, needsAttention, snoozedUntil, isSnoozed, headSha, url, updatedAt, document, can
            case statusNames = "statuses", unreadReplies, notified, notifications, event, backFromSnooze, isWaiting, isSnoozedOnGroup
            case stack, stackKey, actionThread
        }

        /// An older Mac's index has none of the unread and status fields; they read as empty.
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            key = try container.decode(String.self, forKey: .key)
            target = try container.decode(RemoteTarget.self, forKey: .target)
            title = try container.decode(String.self, forKey: .title)
            subtitle = try container.decode(String.self, forKey: .subtitle)
            searchFields = try container.decodeIfPresent([String].self, forKey: .searchFields)
            priority = try container.decodeIfPresent(String.self, forKey: .priority).flatMap(TrialPriority.init(rawValue:))
            status = try container.decodeIfPresent(String.self, forKey: .status)
            needsAttention = try container.decode(Bool.self, forKey: .needsAttention)
            snoozedUntil = try container.decodeIfPresent(Date.self, forKey: .snoozedUntil)
            isSnoozed = try container.decode(Bool.self, forKey: .isSnoozed)
            headSha = try container.decodeIfPresent(String.self, forKey: .headSha)
            url = try container.decodeIfPresent(URL.self, forKey: .url)
            updatedAt = try container.decode(Date.self, forKey: .updatedAt)
            document = try container.decodeIfPresent(DocumentRef.self, forKey: .document)
            can = try container.decode(Abilities.self, forKey: .can)
            statusNames = try container.decodeIfPresent([String].self, forKey: .statusNames) ?? []
            unreadReplies = try container.decodeIfPresent(Int.self, forKey: .unreadReplies) ?? 0
            notified = try container.decodeIfPresent(Bool.self, forKey: .notified) ?? false
            notifications = try container.decodeIfPresent([String].self, forKey: .notifications) ?? []
            event = try container.decodeIfPresent(Event.self, forKey: .event)
            backFromSnooze = try container.decodeIfPresent(Bool.self, forKey: .backFromSnooze) ?? false
            isWaiting = try container.decodeIfPresent(Bool.self, forKey: .isWaiting) ?? false
            isSnoozedOnGroup = try container.decodeIfPresent(Bool.self, forKey: .isSnoozedOnGroup)
            stack = try container.decodeIfPresent(StackSlot.self, forKey: .stack)
            stackKey = try container.decodeIfPresent(String.self, forKey: .stackKey)
            actionThread = try container.decodeIfPresent(ActionThread.self, forKey: .actionThread)
        }
    }

    /// A GitHub notification about something with no review row of its own.
    public struct InboxEntry: Codable, Hashable, Sendable, Identifiable {
        public var id: String           // the notification thread's id
        public var title: String
        public var subtitle: String     // "owner/repo · Review requested"
        public var unread: Bool
        public var url: URL?
        public var updatedAt: Date
        public var reviewKey: String?   // the review it opens, when the Mac published one
        public var target: RemoteTarget?    // the PR it is about, for actions taken on that review
        /// Claude replies on its PR the user hasn't read, which keep a read thread in the Mac's Unread filter.
        public var unreadReplies: Int
        /// Why GitHub notified: "Review requested", "Mentioned", "New activity" on the user's own PR, …
        public var reason: String?
        public var searchFields: [String]?
        public var claudeActive: Bool?
        /// The thread moves onto an archived project row when that row is shown.
        public var foldedWhenArchivedShown: Bool?

        /// What the Unread filter keeps: an unread notification, or unread replies from Claude.
        public var isUnread: Bool { unread || unreadReplies > 0 }

        public init(
            id: String, title: String, subtitle: String, unread: Bool, url: URL?, updatedAt: Date, reviewKey: String?,
            target: RemoteTarget? = nil, unreadReplies: Int = 0, reason: String? = nil
        ) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
            self.unread = unread
            self.url = url
            self.updatedAt = updatedAt
            self.reviewKey = reviewKey
            self.target = target
            self.unreadReplies = unreadReplies
            self.reason = reason
        }

        private enum CodingKeys: String, CodingKey {
            case id, title, subtitle, unread, url, updatedAt, reviewKey, target, unreadReplies, reason, searchFields, claudeActive, foldedWhenArchivedShown
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            title = try container.decode(String.self, forKey: .title)
            subtitle = try container.decode(String.self, forKey: .subtitle)
            unread = try container.decode(Bool.self, forKey: .unread)
            url = try container.decodeIfPresent(URL.self, forKey: .url)
            updatedAt = try container.decode(Date.self, forKey: .updatedAt)
            reviewKey = try container.decodeIfPresent(String.self, forKey: .reviewKey)
            target = try container.decodeIfPresent(RemoteTarget.self, forKey: .target)
            unreadReplies = try container.decodeIfPresent(Int.self, forKey: .unreadReplies) ?? 0
            searchFields = try container.decodeIfPresent([String].self, forKey: .searchFields)
            claudeActive = try container.decodeIfPresent(Bool.self, forKey: .claudeActive)
            foldedWhenArchivedShown = try container.decodeIfPresent(Bool.self, forKey: .foldedWhenArchivedShown)
            reason = try container.decodeIfPresent(String.self, forKey: .reason)
        }
    }

    public struct Suggestion: Codable, Hashable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public let members: [String]

        public init(id: String, name: String, members: [String]) {
            self.id = id
            self.name = name
            self.members = members
        }
    }

    public var suggestions: [Suggestion]?
    /// The repos any project or open review uses; nil from an older Mac.
    public var checkouts: [Checkout]?
    public var generatedAt: Date
    public var macName: String
    public var sections: [Section]
    public var inbox: [InboxEntry]

    public init(generatedAt: Date, macName: String, sections: [Section], inbox: [InboxEntry]) {
        self.generatedAt = generatedAt
        self.macName = macName
        self.sections = sections
        self.inbox = inbox
    }

    public func item(key: String) -> Item? {
        sections.lazy.flatMap(\.items).first { $0.key == key }
    }

    /// Whether publishing the review would add it to a stack on GitHub: a PR is in its stack already.
    public func isStackedWithPullRequest(_ item: Item) -> Bool {
        guard let stack = item.stackKey else { return false }
        return sections.lazy.flatMap(\.items).contains { other in
            guard other.stackKey == stack, other.key != item.key, case .pullRequest = other.target else { return false }
            return true
        }
    }

    /// The inbox thread that opens the review `key`, for reviews that have no row of their own.
    public func inboxEntry(reviewKey key: String) -> InboxEntry? {
        inbox.first { $0.reviewKey == key }
    }

    /// Whether opening the review `key` would mark anything read: its row or an inbox thread that opens it.
    public func hasUnread(key: String) -> Bool {
        if let item = item(key: key), item.isUnread || item.unreadReplies > 0 || item.notified || item.backFromSnooze {
            return true
        }
        return inbox.contains { $0.reviewKey == key && $0.isUnread }
    }

    /// The index as it will read once the Mac marks `keys` read, so the phone clears them before it hears back.
    public func markingRead(_ keys: Set<String>) -> RemoteIndex {
        guard !keys.isEmpty else { return self }
        var index = self
        for section in index.sections.indices {
            for row in index.sections[section].items.indices where keys.contains(index.sections[section].items[row].key) {
                index.sections[section].items[row].markRead()
            }
        }
        for thread in index.inbox.indices where index.inbox[thread].reviewKey.map(keys.contains) == true {
            index.inbox[thread].unread = false
            index.inbox[thread].unreadReplies = 0
        }
        return index
    }

    /// The index as it will read once the Mac makes the edit, so the phone shows it at once.
    public func applying(_ edit: RemoteAction.GroupEdit) -> RemoteIndex {
        var index = self
        for position in index.sections.indices where index.sections[position].groups != nil {
            index.sections[position].apply(edit)
        }
        return index
    }

    /// Narrow the counts and the list together. Sort before search changes the project ranks.
    public func scoped(search: SidebarSearch, showsArchived: Bool, showsInbox: Bool, sort: SidebarSort) -> RemoteIndex {
        var result = self
        result.sections = sections.filter { showsArchived || $0.archived != true }
            .sorted { $0.precedes($1, by: sort) }
        if !showsInbox {
            result.inbox = []
        } else if showsArchived {
            result.inbox.removeAll { $0.foldedWhenArchivedShown == true }
        }
        guard search.isActive else { return result }
        result.suggestions = nil
        result.sections = result.sections.compactMap { section in
            if section.lastActivity != nil && search.matches([section.title]) { return section }
            var section = section
            // A group whose name matches shows all its reviews.
            let named = Set((section.groups ?? []).filter { search.matches([$0.group.name]) }.flatMap(\.group.members))
            section.items.removeAll { !named.contains($0.key) && !search.matches($0.searchFields ?? [$0.title, $0.subtitle]) }
            return section.items.isEmpty ? nil : section
        }
        result.inbox.removeAll { !search.matches($0.searchFields ?? [$0.title, $0.subtitle]) }
        return result
    }

    public struct InboxRows {
        public var shown: [InboxEntry] = []
        public var read: [InboxEntry] = []
    }

    public func inboxRows(searching: Bool) -> InboxRows {
        if searching { return InboxRows(shown: inbox) }
        var rows = InboxRows()
        var active: [InboxEntry] = []
        for thread in inbox {
            if thread.claudeActive == true { active.append(thread) }
            else if thread.isUnread { rows.shown.append(thread) }
            else { rows.read.append(thread) }
        }
        rows.shown = active + rows.shown
        return rows
    }

    public func filtered(by filter: SidebarFilter, sort: SidebarSort = .newest) -> RemoteIndex {
        scoped(search: SidebarSearch(""), showsArchived: false, showsInbox: true, sort: sort)
            .applying(filter, sort: sort)
    }

    /// The publisher supplies newest order with stacks together. By priority, a stack goes where its most urgent review
    /// does, as on the Mac.
    public func applying(_ filter: SidebarFilter, sort: SidebarSort) -> RemoteIndex {
        var index = self
        index.sections = sections.compactMap { section in
            var section = section
            if filter.isActive {
                section.items = section.items.filter { $0.notified || filter.matches($0.statuses, priority: $0.priority) }
                if section.items.isEmpty && !(filter.showsDoneProjects && section.isDone == true) { return nil }
            }
            if sort == .priority {
                let urgentFirst = section.items.sorted {
                    let (left, right) = ($0.priority?.rank ?? Int.max, $1.priority?.rank ?? Int.max)
                    return left != right ? left < right : $0.updatedAt > $1.updatedAt
                }
                section.items = StackSlot.keepingTogether(urgentFirst) { item in
                    item.stackKey.map { ($0, item.stack?.position ?? 0) }
                }
            }
            return section
        }
        if filter.statuses.contains(.unread) { index.inbox = inbox.filter(\.isUnread) }
        return index
    }

    /// How many rows `statuses` keeps, counting the unread inbox threads under Unread as the Mac's filter bar does.
    public func count(matching statuses: Set<SidebarStatus>) -> Int {
        let rows = sections.lazy.flatMap(\.items).count { !$0.statuses.isDisjoint(with: statuses) }
        return rows + (statuses.contains(.unread) ? inbox.count(where: \.isUnread) : 0)
    }
}

extension RemoteIndex.Section {
    /// Follows the Mac's rules: a group left with one review goes away, and only this section's reviews can join.
    fileprivate mutating func apply(_ edit: RemoteAction.GroupEdit) {
        switch edit {
        case .create(let id, let name, let members):
            let keys = keys(of: members)
            guard keys.count == members.count, keys.count > 1, groups?.contains(where: { $0.id == id }) == false else { return }
            detach(keys)
            groups?.append(.init(group: ReviewGroup(id: id, name: name.isEmpty ? "New group" : name, members: keys), progress: nil))
        case .add(let id, let members):
            guard let group = groups?.first(where: { $0.id == id })?.group else { return }
            let added = keys(of: members).filter { !group.members.contains($0) }
            detach(added)
            change(id) { $0.group.members += added; $0.progress = nil; $0.deployable = nil }
        case .remove(let members):
            detach(keys(of: members))
        case .rename(let id, let name):
            change(id) { $0.group.name = name }
        case .ungroup(let id):
            groups?.removeAll { $0.id == id }
        }
    }

    private func keys(of targets: [RemoteTarget]) -> [String] {
        targets.compactMap { target in items.first { $0.target == target }?.key }
    }

    private mutating func change(_ id: ReviewGroup.ID, _ change: (inout RemoteIndex.Group) -> Void) {
        guard let index = groups?.firstIndex(where: { $0.id == id }) else { return }
        change(&groups![index])
    }

    private mutating func detach(_ keys: [String]) {
        let leaving = Set(keys)
        for group in groups ?? [] where !leaving.isDisjoint(with: group.group.members) {
            change(group.id) {
                $0.group.members.removeAll(where: leaving.contains)
                $0.progress = nil
                $0.deployable = nil
            }
            if group.group.members.count - leaving.intersection(group.group.members).count < 2 {
                groups?.removeAll { $0.id == group.id }
            }
        }
    }
}

/// One review as the Mac's page shows it, versioned by the head it was rendered at.
public struct RemoteReview: Codable, Hashable, Sendable {
    public var key: String
    public var headSha: String?
    /// What `window.lgtm.render`, `setHeader` and `setTimeline` take, exactly as the Mac passes them.
    public var diff: JSONValue?
    /// The fields of `diff` that differ when it shows only what came after the last review. Nil when nothing did, and from an
    /// older Mac, whose `diff` is whichever one its window showed.
    public var sinceLastReview: JSONValue?
    public var header: JSONValue?
    public var timeline: JSONValue?
    /// The whole diff was too big to send; the conversation, and the diff since the last review if it fits, still are.
    public var diffOmitted: Bool
    /// Nil when the user can't ask for reviews on it, and from an older Mac, which couldn't run the change.
    public var reviewers: RemoteReviewers?
    /// The T3 thread the review's messages go to. Nil without one, and from an older Mac.
    public var thread: T3Thread?

    public init(
        key: String, headSha: String?, diff: JSONValue?, header: JSONValue?, timeline: JSONValue?, diffOmitted: Bool = false,
        reviewers: RemoteReviewers? = nil
    ) {
        self.key = key
        self.headSha = headSha
        self.diff = diff
        self.header = header
        self.timeline = timeline
        self.diffOmitted = diffOmitted
        self.reviewers = reviewers
    }

    /// Both diffs came, so the user can switch between them.
    public var canToggleSinceLastReview: Bool { sinceLastReview != nil && !diffOmitted }

    /// Whether to show only what came after the last review, given the user's pick; alone, it shows whatever the pick.
    public func showsSinceLastReview(picked: Bool) -> Bool { sinceLastReview != nil && (picked || diffOmitted) }

    /// What `window.lgtm.render` takes for either diff, with the same comments and threads.
    public func diff(sinceLastReview: Bool) -> JSONValue? {
        guard sinceLastReview, case .object(let changes)? = self.sinceLastReview, case .object(let fields)? = diff else { return diff }
        return .object(fields.merging(changes) { _, change in change })
    }
}
