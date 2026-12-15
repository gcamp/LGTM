import Foundation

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
