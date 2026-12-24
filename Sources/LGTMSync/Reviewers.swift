import Foundation

/// Someone on GitHub; bots are drawn more quietly.
public struct GitHubActor: Codable, Hashable, Sendable {
    public var login: String
    public var isBot: Bool
    public var avatarURL: String?
    public var id: String?          // the node id, fetched only where a mutation needs it (assignees)

    public init(login: String, isBot: Bool, avatarURL: String? = nil, id: String? = nil) {
        self.login = login
        self.isBot = isBot
        self.avatarURL = avatarURL
        self.id = id
    }

    public static func isBot(login: String, typename: String?) -> Bool {
        typename == "Bot" || login.hasSuffix("[bot]")
    }
}

/// A reviewer and where they stand: their latest review's `GitHubClient.verdict`, or REQUESTED while a review is asked of them.
public struct ReviewerVerdict: Codable, Hashable, Sendable {
    public var reviewer: GitHubActor
    public var verdict: String

    public init(reviewer: GitHubActor, verdict: String) {
        self.reviewer = reviewer
        self.verdict = verdict
    }
}

/// Someone the Add Reviewer picker offers: a user login, or a team as "org/slug".
public struct ReviewerCandidate: Codable, Hashable, Sendable, Identifiable {
    public enum Source: String, Codable, Hashable, Sendable {
        case claude, github, maintainer, search
    }

    public var login: String
    public var name: String?
    public var avatarURL: String?
    public var isTeam: Bool
    public var reason: String?
    public var source: Source

    public var id: String { login.lowercased() }
    public var actor: GitHubActor { GitHubActor(login: login, isBot: false, avatarURL: avatarURL) }

    /// The SF Symbol for who suggested them.
    public var symbol: String {
        switch source {
        case .claude: "sparkles"
        case .github: "arrow.triangle.pull"
        case .maintainer: "clock.arrow.circlepath"
        case .search: "person"
        }
    }

    /// GitHub serves any user's avatar at this address; teams have none.
    public static func avatarURL(for login: String) -> String? {
        login.contains("/") ? nil : "https://github.com/\(login).png?size=48"
    }

    public init(
        login: String, name: String? = nil, avatarURL: String? = nil, isTeam: Bool = false, reason: String? = nil, source: Source
    ) {
        self.login = login
        self.name = name
        self.avatarURL = avatarURL
        self.isTeam = isTeam
        self.reason = reason
        self.source = source
    }

    /// A later source naming the same person can still supply their name and picture.
    mutating func fill(from other: ReviewerCandidate) {
        if name == nil { name = other.name }
        if other.avatarURL != nil && (avatarURL == nil || avatarURL == Self.avatarURL(for: login)) { avatarURL = other.avatarURL }
    }
}

public enum ReviewerSuggestions {
    /// The lists in priority order, each login once at its first place, minus excluded logins and bots.
    /// Search hits already match the query; the suggestions are filtered by it here.
    public static func merge(_ lists: [[ReviewerCandidate]], excluding: Set<String>, query: String = "") -> [ReviewerCandidate] {
        let excluded = Set(excluding.map { $0.lowercased() })
        var merged: [ReviewerCandidate] = []
        var positions: [String: Int] = [:]
        for candidate in lists.joined() {
            guard !excluded.contains(candidate.id), !GitHubActor.isBot(login: candidate.login, typename: nil) else { continue }
            guard candidate.source == .search || matches(candidate, query: query) else { continue }
            if let position = positions[candidate.id] {
                merged[position].fill(from: candidate)
            } else {
                positions[candidate.id] = merged.count
                merged.append(candidate)
            }
        }
        return merged
    }

    public static func matches(_ candidate: ReviewerCandidate, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return true }
        return candidate.login.localizedCaseInsensitiveContains(query) || candidate.name?.localizedCaseInsensitiveContains(query) == true
    }
}

/// A reviewer as the Mac's inspector and the phone's Reviewers sheet list them.
public struct ReviewerEntry: Hashable, Identifiable, Sendable {
    public enum Status: Hashable, Sendable {
        case requested
        case reviewed(String)   // the latest review's `GitHubClient.verdict`
        case held               // chosen for a trial or draft, requested when it is published

        public var title: String {
            switch self {
            case .requested: "Requested"
            case .held: "On publish"
            case .reviewed("APPROVED"): "Approved"
            case .reviewed("APPROVAL_RECOMMENDED"): "Recommended approval"
            case .reviewed("CHANGES_REQUESTED"): "Changes requested"
            case .reviewed("DISMISSED"): "Dismissed"
            case .reviewed: "Commented"
            }
        }

        public var symbol: String {
            switch self {
            case .requested: "clock"
            case .held: "paperplane"
            case .reviewed("APPROVED"), .reviewed("APPROVAL_RECOMMENDED"): "checkmark"
            case .reviewed("CHANGES_REQUESTED"): "exclamationmark.bubble"
            case .reviewed("DISMISSED"): "minus.circle"
            case .reviewed: "text.bubble"
            }
        }
    }

    public var actor: GitHubActor
    public var status: Status
    public var isPending: Bool      // a change sent to GitHub and not yet confirmed

    public init(actor: GitHubActor, status: Status, isPending: Bool = false) {
        self.actor = actor
        self.status = status
        self.isPending = isPending
    }

    public var id: String { actor.login.lowercased() }
    public var isTeam: Bool { actor.login.contains("/") }
    public var canRemove: Bool { !isPending && (status == .requested || status == .held) }

    public var canRerequest: Bool {
        guard !isPending, !actor.isBot, !isTeam, case .reviewed = status else { return false }
        return true
    }

    static func placeholder(_ login: String) -> GitHubActor {
        GitHubActor(login: login, isBot: false, avatarURL: ReviewerCandidate.avatarURL(for: login))
    }
}

/// A reviewer change sent to GitHub, shown before the refreshed conversation confirms it.
public enum ReviewerChange: Codable, Hashable, Sendable {
    case add(GitHubActor)
    case remove(String)
    case rerequest(String)

    public var isAdd: Bool {
        if case .add = self { return true }
        return false
    }

    public var login: String {
        switch self {
        case .add(let actor): actor.login
        case .remove(let login), .rerequest(let login): login
        }
    }

    public var verb: String {
        switch self {
        case .add: "request a review from"
        case .remove: "remove the review request for"
        case .rerequest: "re-request a review from"
        }
    }
}

public enum ReviewerRoster {
    /// GitHub's reviewers, then the held picks it doesn't list yet, with the in-flight changes applied on top.
    public static func entries(github: [ReviewerVerdict], held: [String], changes: [ReviewerChange]) -> [ReviewerEntry] {
        var entries = github.map { verdict in
            ReviewerEntry(actor: verdict.reviewer, status: verdict.verdict == "REQUESTED" ? .requested : .reviewed(verdict.verdict))
        }
        for login in held where !entries.contains(where: { $0.id == login.lowercased() }) {
            entries.append(ReviewerEntry(actor: ReviewerEntry.placeholder(login), status: .held))
        }
        for change in changes {
            let index = entries.firstIndex { $0.id == change.login.lowercased() }
            switch change {
            case .add(let actor):
                if let index {
                    entries[index].status = .requested
                    entries[index].isPending = true
                } else {
                    entries.append(ReviewerEntry(actor: actor, status: .requested, isPending: true))
                }
            case .remove:
                if let index { entries.remove(at: index) }
            case .rerequest:
                if let index {
                    entries[index].status = .requested
                    entries[index].isPending = true
                }
            }
        }
        return entries
    }

    /// Who a picker leaves out: everyone already listed, and `people`, the author and the user.
    public static func excluded(_ entries: [ReviewerEntry], people: [String?]) -> Set<String> {
        Set(entries.map(\.id)).union(people.compactMap { $0?.lowercased() }.filter { !$0.isEmpty })
    }
}

/// What the phone's Reviewers sheet shows for a review whose reviewers the user can change.
public struct RemoteReviewers: Codable, Hashable, Sendable {
    public var github: [ReviewerVerdict]
    /// Picks waiting for the trial or draft to be published.
    public var held: [String]
    /// A trial or draft: new picks are held rather than requested now.
    public var holds: Bool
    /// Claude's, then GitHub's, then the changed files' recent committers.
    public var suggestions: [ReviewerCandidate]
    public var author: String?
    public var viewer: String?
    /// Whose `RemotePeople` the search looks through; nil for a trial with no GitHub origin.
    public var repo: String?

    public init(
        github: [ReviewerVerdict], held: [String], holds: Bool, suggestions: [ReviewerCandidate], author: String? = nil,
        viewer: String? = nil, repo: String? = nil
    ) {
        self.github = github
        self.held = held
        self.holds = holds
        self.suggestions = suggestions
        self.author = author
        self.viewer = viewer
        self.repo = repo
    }

    /// The Mac's list with `changes` the phone queued on top; on a trial or draft they edit the held picks.
    public func entries(changes: [ReviewerChange]) -> [ReviewerEntry] {
        guard holds else { return ReviewerRoster.entries(github: github, held: [], changes: changes) }
        var held = held
        var requests: [ReviewerChange] = []
        for change in changes {
            let index = held.firstIndex { $0.lowercased() == change.login.lowercased() }
            switch change {
            case .add: if index == nil { held.append(change.login) }
            case .remove: if let index { held.remove(at: index) } else { requests.append(change) }
            case .rerequest: requests.append(change)
            }
        }
        return ReviewerRoster.entries(github: github, held: held, changes: requests)
    }

    /// Who can still be added: the suggestions, then with a query the repo's people and teams it matches.
    public func candidates(query: String, people: RemotePeople?, changes: [ReviewerChange]) -> [ReviewerCandidate] {
        let searches = !query.trimmingCharacters(in: .whitespaces).isEmpty
        let hits = searches ? (people?.people ?? []).filter { ReviewerSuggestions.matches($0, query: query) } : []
        let excluded = ReviewerRoster.excluded(entries(changes: changes), people: [author, viewer, people?.viewer])
        return ReviewerSuggestions.merge([suggestions, hits], excluding: excluded, query: query)
    }

    /// Nobody but bots was asked or reviewed it, though it is out for review; the Mac's No Reviewer button.
    public func needsReviewer(changes: [ReviewerChange]) -> Bool {
        !holds && hasNobody(changes: changes)
    }

    /// Nobody but bots is asked, held or reviewed it.
    public func hasNobody(changes: [ReviewerChange]) -> Bool {
        entries(changes: changes).allSatisfy { $0.actor.isBot || $0.id == author?.lowercased() }
    }
}

/// Everyone a repo's reviews can be asked of, so the phone can search them without GitHub.
public struct RemotePeople: Codable, Hashable, Sendable {
    public var repo: String
    public var viewer: String?
    public var people: [ReviewerCandidate]

    public init(repo: String, viewer: String?, people: [ReviewerCandidate]) {
        self.repo = repo
        self.viewer = viewer
        self.people = people
    }
}
