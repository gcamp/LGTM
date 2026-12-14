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

/// Turns the API urls a notification carries into the github.com page to open.
enum GitHubURL {
    private static let apiRepos = "https://api.github.com/repos/"

    /// ["owner", "name", "pulls", "12"] for https://api.github.com/repos/owner/name/pulls/12.
    private static func components(_ apiURL: String?) -> [String]? {
        guard let apiURL, apiURL.hasPrefix(apiRepos) else { return nil }
        let parts = apiURL.dropFirst(apiRepos.count).split(separator: "/").map(String.init)
        return parts.count >= 2 ? parts : nil
    }

    static func number(fromAPI apiURL: String?) -> Int? {
        guard let parts = components(apiURL), parts.count == 4, parts[2] == "pulls" || parts[2] == "issues" else { return nil }
        return Int(parts[3])
    }

    static func html(subjectURL: String?, latestCommentURL: String?, kind: InboxSubjectKind, repository: URL) -> URL {
        let repo = repository.absoluteString
        switch kind {
        case .discussion: return URL(string: "\(repo)/discussions") ?? repository
        case .checkSuite: return URL(string: "\(repo)/actions") ?? repository
        case .securityAlert: return URL(string: "\(repo)/security") ?? repository
        default: break
        }
        guard let parts = components(subjectURL), parts.count == 4 else { return repository }
        let base = "https://github.com/\(parts[0])/\(parts[1])"
        let page: String
        switch parts[2] {
        case "pulls": page = "\(base)/pull/\(parts[3])"
        case "issues": page = "\(base)/issues/\(parts[3])"
        case "commits": page = "\(base)/commit/\(parts[3])"
        // A release's API id isn't its tag, so the list is the closest page.
        case "releases": page = "\(base)/releases"
        default: return repository
        }
        return URL(string: page + commentAnchor(latestCommentURL, subjectURL: subjectURL)) ?? repository
    }

    /// "#issuecomment-1" or "#discussion_r1" when the thread's latest activity is a comment.
    static func commentAnchor(_ latestCommentURL: String?, subjectURL: String?) -> String {
        guard let latestCommentURL, latestCommentURL != subjectURL, let parts = components(latestCommentURL),
              parts.count == 5, parts[3] == "comments", let id = Int(parts[4]) else { return "" }
        switch parts[2] {
        case "issues": return "#issuecomment-\(id)"
        case "pulls": return "#discussion_r\(id)"
        default: return ""
        }
    }
}

/// GitHub shows its notification bar (Done, Unsubscribe, next) on a page whose URL carries this, as from /notifications.
enum NotificationReferrer {
    static let parameter = "notification_referrer_id"

    /// Base64 of "018:NotificationThread<thread id>:<user id>", as Gitify builds it.
    static func id(threadId: String, userId: Int) -> String {
        Data("018:NotificationThread\(threadId):\(userId)".utf8).base64EncodedString()
    }

    /// `url` with the referrer added to its query, keeping its other parameters and fragment.
    static func url(_ url: URL, threadId: String, userId: Int?) -> URL {
        guard let userId, var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let value = id(threadId: threadId, userId: userId).addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { return url }
        var items = components.percentEncodedQueryItems ?? []
        items.removeAll { $0.name == parameter }
        items.append(URLQueryItem(name: parameter, value: value))
        components.percentEncodedQueryItems = items
        return components.url ?? url
    }

    /// The thread a page's referrer names, as `id(threadId:userId:)` encoded it.
    static func threadId(in url: URL) -> String? {
        guard let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                  .first(where: { $0.name == parameter })?.value,
              let data = Data(base64Encoded: value), let decoded = String(data: data, encoding: .utf8),
              let match = decoded.firstMatch(of: /NotificationThread(\d+):/)
        else { return nil }
        return String(match.1)
    }
}

/// The notification bar's Done posts its form to /notifications/beta/archive (`?shelf_bar=true` on wide pages).
enum InboxDoneAction {
    static let actions = ["archive", "mark_as_done", "done"]

    static func matches(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host()?.lowercased(), host == "github.com" else { return false }
        let parts = url.pathComponents
        guard parts.count >= 3, parts[1] == "notifications", let last = parts.last else { return false }
        return actions.contains(last)
    }

    /// The same test on a URL path, for the page script.
    static var pathPattern: String {
        "^/notifications/(?:[^?#]+/)?(?:\(actions.joined(separator: "|")))/?$"
    }
}

/// `gh api -i` output: status line, headers, blank line, body.
struct HTTPResponse: Sendable {
    var status: Int
    var headers: [String: String]   // lowercased names
    var body: Substring

    /// gh ends the status line with LF and headers with CRLF, which Swift reads as a single Character.
    static func parse(_ text: String) -> HTTPResponse? {
        let ends = ["\r\n\r\n", "\n\n", "\n\r\n"].compactMap { text.range(of: $0, options: .literal) }
        let end = ends.min { $0.lowerBound < $1.lowerBound }
        let head = end.map { text[..<$0.lowerBound] } ?? text[...]
        let lines = head.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let status = Int(parts[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return HTTPResponse(status: status, headers: headers, body: end.map { text[$0.upperBound...] } ?? "")
    }

    /// The `gh api` path of the Link header's next page, e.g. "notifications?page=2".
    static func nextPagePath(_ link: String?) -> String? {
        guard let link else { return nil }
        for entry in link.split(separator: ",") where entry.contains(#"rel="next""#) {
            guard let start = entry.firstIndex(of: "<"), let end = entry.firstIndex(of: ">"), start < end else { continue }
            let url = entry[entry.index(after: start)..<end]
            let prefix = "https://api.github.com/"
            return url.hasPrefix(prefix) ? String(url.dropFirst(prefix.count)) : String(url)
        }
        return nil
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

/// Read and done marks the user made here, applied over polls until GitHub agrees or the thread moves again.
struct InboxOverrides: Equatable {
    var read: [InboxItem.ID: Date] = [:]    // thread id → its updatedAt when marked
    var done: [InboxItem.ID: Date] = [:]

    /// `items` with these marks, plus threads of `previous` in `held` that GitHub no longer lists, so the one the user
    /// is on doesn't vanish; marking it done here still removes it.
    func apply(to items: [InboxItem], holding held: Set<InboxItem.ID>, previous: [InboxItem]) -> [InboxItem] {
        var result = apply(to: items)
        let listed = Set(items.map(\.id))
        for var item in previous where held.contains(item.id) && !listed.contains(item.id) && done[item.id] == nil {
            item.doneOnGitHub = true
            item.unread = false
            let index = result.firstIndex { $0.updatedAt < item.updatedAt } ?? result.endIndex
            result.insert(item, at: index)
        }
        return result
    }

    func apply(to items: [InboxItem]) -> [InboxItem] {
        items.compactMap { item in
            if let doneAt = done[item.id], item.updatedAt <= doneAt || !item.unread { return nil }
            var item = item
            if let readAt = read[item.id], item.updatedAt <= readAt { item.unread = false }
            return item
        }
    }

    /// Forgets marks on threads GitHub no longer lists, and done marks on threads someone else's activity made unread.
    /// The user's own review or comment moves a thread but leaves it read, so it stays done.
    mutating func prune(keeping items: [InboxItem]) {
        let ids = Set(items.map(\.id))
        let reopened = Set(items.filter { item in done[item.id].map { item.unread && item.updatedAt > $0 } ?? false }.map(\.id))
        read = read.filter { ids.contains($0.key) }
        done = done.filter { ids.contains($0.key) && !reopened.contains($0.key) }
    }

    /// Threads to announce: new since the previous poll, or updated since then.
    static func newThreads(in items: [InboxItem], previous: [InboxItem.ID: Date]) -> [InboxItem] {
        items.filter { item in
            guard item.unread else { return false }
            guard let seen = previous[item.id] else { return true }
            return item.updatedAt > seen
        }
    }
}

/// Threads marked done in LGTM, the `inbox_done` table: GitHub's API keeps listing them, so LGTM has to remember.
enum InboxDoneMarks {
    static func load(in db: Database = .shared) -> [InboxItem.ID: Date] {
        var done: [InboxItem.ID: Date] = [:]
        for row in (try? db.query("SELECT thread_id, updated_at FROM inbox_done")) ?? [] {
            guard let id = row.string("thread_id"), let updatedAt = row.date("updated_at") else { continue }
            done[id] = updatedAt
        }
        return done
    }

    static func save(_ done: [InboxItem.ID: Date], in db: Database = .shared) {
        do {
            try db.transaction {
                try db.execute("DELETE FROM inbox_done")
                for (id, updatedAt) in done {
                    try db.execute("INSERT INTO inbox_done (thread_id, updated_at) VALUES (?, ?)", id, updatedAt)
                }
            }
        } catch {
            NSLog("LGTM: couldn't save the inbox done marks: \(error)")
        }
    }
}
