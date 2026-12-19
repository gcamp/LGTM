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
    public static func review(_ key: String) -> String {
        "review." + String(key.unicodeScalars.map { scalar in
            scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || "_-.".unicodeScalars.contains(scalar))
                ? Character(scalar) : "-"
        }).prefix(180)
    }
}

/// The phone's home screen: what needs the user, grouped as the Mac's sidebar groups it, and the unread inbox.
public struct RemoteIndex: Codable, Hashable, Sendable {
    public struct Section: Codable, Hashable, Sendable, Identifiable {
        public var title: String
        public var items: [Item]
        public var id: String { title }

        public init(title: String, items: [Item]) {
            self.title = title
            self.items = items
        }
    }

    /// What the phone may queue on a review; the Mac checks again when it runs the action.
    public struct Abilities: Codable, Hashable, Sendable {
        public var approve = false
        public var merge = false
        public var autoMerge = false
        /// Nil when the review has no changes-requested state to mark; else whether it is marked.
        public var handled: Bool?
        public var sendToGitHub = false
        public var quickActions: [QuickActionOption] = []

        public init() {}
    }

    public struct QuickActionOption: Codable, Hashable, Sendable, Identifiable {
        public var id: String       // the Mac's `QuickAction` raw value
        public var title: String

        public init(id: String, title: String) {
            self.id = id
            self.title = title
        }
    }

    public struct Item: Codable, Hashable, Sendable, Identifiable {
        public var key: String          // the review's key on the Mac, used in `lgtm://review/<key>`
        public var target: RemoteTarget
        public var title: String
        public var subtitle: String     // "owner/repo#12" or the trial's branch
        public var status: String?      // "CI failing", "Claude replied", …
        public var needsAttention: Bool
        public var snoozedUntil: Date?
        public var isSnoozed: Bool
        public var headSha: String?
        public var url: URL?
        public var updatedAt: Date
        public var document: DocumentRef?
        public var can: Abilities
        public var id: String { key }

        public init(
            key: String, target: RemoteTarget, title: String, subtitle: String, status: String?, needsAttention: Bool,
            isSnoozed: Bool = false, snoozedUntil: Date? = nil, headSha: String?, url: URL?, updatedAt: Date,
            document: DocumentRef? = nil, can: Abilities = Abilities()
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

        public init(
            id: String, title: String, subtitle: String, unread: Bool, url: URL?, updatedAt: Date, reviewKey: String?,
            target: RemoteTarget? = nil
        ) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
            self.unread = unread
            self.url = url
            self.updatedAt = updatedAt
            self.reviewKey = reviewKey
            self.target = target
        }
    }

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

    /// The inbox thread that opens the review `key`, for reviews that have no row of their own.
    public func inboxEntry(reviewKey key: String) -> InboxEntry? {
        inbox.first { $0.reviewKey == key }
    }
}

/// One review as the Mac's page shows it, versioned by the head it was rendered at.
public struct RemoteReview: Codable, Hashable, Sendable {
    public var key: String
    public var headSha: String?
    /// What `window.lgtm.render`, `setHeader` and `setTimeline` take, exactly as the Mac passes them.
    public var diff: JSONValue?
    public var header: JSONValue?
    public var timeline: JSONValue?
    /// The diff was too big to send; the conversation still is.
    public var diffOmitted: Bool

    public init(key: String, headSha: String?, diff: JSONValue?, header: JSONValue?, timeline: JSONValue?, diffOmitted: Bool = false) {
        self.key = key
        self.headSha = headSha
        self.diff = diff
        self.header = header
        self.timeline = timeline
        self.diffOmitted = diffOmitted
    }
}
