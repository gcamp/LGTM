import Foundation

/// What a notification thread is about.
enum InboxSubjectKind: Codable, Hashable, Sendable {
    case pullRequest, issue, release, discussion, commit, checkSuite, securityAlert, other

    init(apiType: String) {
        switch apiType {
        case "PullRequest": self = .pullRequest
        case "Issue": self = .issue
        case "Release": self = .release
        case "Discussion": self = .discussion
        case "Commit": self = .commit
        case "CheckSuite", "WorkflowRun": self = .checkSuite
        case "RepositoryVulnerabilityAlert", "RepositoryDependabotAlertsThread", "SecurityAdvisory": self = .securityAlert
        default: self = .other
        }
    }
}

enum InboxSubjectState: Codable, Hashable, Sendable {
    case open, draft, merged, closed
}

enum CIState: Codable, Hashable, Sendable {
    case passing, failing, pending

    /// A PR head commit's `statusCheckRollup.state`; nil when it has no checks.
    init?(rollup: String?) {
        switch rollup {
        case "SUCCESS": self = .passing
        case "FAILURE", "ERROR": self = .failing
        case "PENDING", "EXPECTED": self = .pending
        default: return nil
        }
    }
}

/// What the notifications API leaves out about a PR or issue, from GraphQL.
struct InboxDetails: Codable, Hashable, Sendable {
    var state: InboxSubjectState
    var ci: CIState?
    var author: String?
}

/// A GitHub notification thread in the inbox, read or unread.
struct InboxItem: Codable, Identifiable, Hashable, Sendable {
    var id: String              // thread id
    var reason: String          // API reason, e.g. "review_requested"
    var kind: InboxSubjectKind
    var title: String
    var repo: String            // "owner/name"
    var number: Int?            // PR or issue number
    var url: URL                // where clicking goes
    var updatedAt: Date
    var unread: Bool
    var details: InboxDetails?
    /// GitHub stopped listing it, almost always because it was marked done there; kept while the user is on it.
    var doneOnGitHub = false

    var shortRepo: String { GitHubRepo.shortName(repo) }
    var location: String { number.map { "\(shortRepo)#\($0)" } ?? shortRepo }
    var reasonLabel: String { InboxReason.label(reason) }
    var shortReasonLabel: String { InboxReason.shortLabel(reason) }

    /// Details stay valid until the thread moves.
    var detailsKey: String? {
        guard let number, kind == .pullRequest || kind == .issue else { return nil }
        return "\(repo)#\(number)@\(updatedAt.timeIntervalSince1970)"
    }
}

enum InboxReason {
    static func label(_ reason: String) -> String {
        switch reason {
        case "review_requested": "Review requested"
        case "mention": "Mentioned"
        case "team_mention": "Team mentioned"
        case "author": "Author"
        case "comment": "Comment"
        case "assign": "Assigned"
        case "state_change": "State change"
        case "ci_activity": "CI"
        case "subscribed", "manual": "Subscribed"
        case "security_alert": "Security alert"
        case "invitation": "Invitation"
        case "approval_requested": "Approval requested"
        default: reason.replacingOccurrences(of: "_", with: " ").capitalizedFirst
        }
    }

    /// The row caption's form, a word where `label` takes two, so the repo keeps its room.
    static func shortLabel(_ reason: String) -> String {
        switch reason {
        case "review_requested": "Review"
        case "team_mention": "Team"
        case "state_change": "State"
        case "security_alert": "Security"
        case "approval_requested": "Approval"
        default: label(reason)
        }
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

/// A thread as `GET /notifications` returns it, decoded with `.convertFromSnakeCase`.
struct NotificationThread: Decodable, Sendable {
    struct Subject: Decodable, Sendable {
        var title: String
        var url: String?
        var latestCommentUrl: String?
        var type: String
    }
    struct Repository: Decodable, Sendable {
        var fullName: String
        var htmlUrl: URL
    }
    var id: String
    var unread: Bool
    var reason: String
    var updatedAt: Date
    var subject: Subject
    var repository: Repository

    var item: InboxItem {
        let kind = InboxSubjectKind(apiType: subject.type)
        let number = (kind == .pullRequest || kind == .issue) ? GitHubURL.number(fromAPI: subject.url) : nil
        return InboxItem(
            id: id, reason: reason, kind: kind, title: subject.title, repo: repository.fullName, number: number,
            url: GitHubURL.html(
                subjectURL: subject.url, latestCommentURL: subject.latestCommentUrl, kind: kind, repository: repository.htmlUrl),
            updatedAt: updatedAt, unread: unread)
    }

    static func decodeList(_ data: Data) throws -> [NotificationThread] {
        let decoder = StateCoding.decoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode([NotificationThread].self, from: data)
    }
}

/// What the last `GET /notifications` returned, sent back so an unchanged inbox answers 304.
struct InboxValidators: Equatable, Sendable {
    var etag: String?
    var lastModified: String?

    init(etag: String?, lastModified: String?) {
        self.etag = etag
        self.lastModified = lastModified
    }

    init(_ response: HTTPResponse) {
        self.init(etag: response.headers["etag"], lastModified: response.headers["last-modified"])
    }

    var requestHeaders: [String] {
        var args: [String] = []
        if let etag { args += ["-H", "If-None-Match: \(etag)"] }
        if let lastModified { args += ["-H", "If-Modified-Since: \(lastModified)"] }
        return args
    }
}

enum InboxPolling {
    static let defaultInterval: Double = 60
    static let fullFetchInterval: Double = 300

    /// GitHub's X-Poll-Interval is the minimum wait between polls.
    static func interval(header: String?) -> Double {
        guard let header, let seconds = Double(header), seconds > 0 else { return defaultInterval }
        return max(seconds, 30)
    }
}
