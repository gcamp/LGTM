import Foundation

/// A link that opens a trial or a project in the app, for agents to hand the user.
public enum DeepLink: Hashable, Sendable {
    case trial(TrialID)
    case project(ProjectID)

    public static let scheme = "lgtm"
    /// The loopback port the app serves `webURL` on.
    public static let port: UInt16 = 47817

    private var parts: (kind: String, id: String) {
        switch self {
        case .trial(let id): ("trial", id)
        case .project(let id): ("project", id)
        }
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = parts.kind
        components.path = "/" + parts.id
        return components.url!
    }

    /// The same link over http, which chat apps that only open web links (T3) still follow.
    public var webURL: URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(Self.port)
        components.path = "/\(parts.kind)/\(parts.id)"
        return components.url!
    }

    /// Reads `lgtm://trial/<id>` or `lgtm://project/<id>`.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        self.init(kind: components.host, id: String(components.path.drop { $0 == "/" }))
    }

    /// Reads the head of an HTTP request for `webURL`. Navigations another site started are refused.
    public init?(httpRequest head: String) {
        let lines = head.components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ")
        guard request.count == 3, request[0] == "GET", let components = URLComponents(string: String(request[1])) else { return nil }
        let fetchSite = lines.dropFirst().lazy.compactMap { line -> Substring? in
            let pair = line.split(separator: ":", maxSplits: 1)
            guard pair.count == 2, pair[0].lowercased() == "sec-fetch-site" else { return nil }
            return pair[1].drop { $0 == " " }
        }.first
        guard fetchSite == nil || fetchSite == "none" else { return nil }
        let path = components.path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count == 3, path[0].isEmpty else { return nil }
        self.init(kind: String(path[1]), id: String(path[2]))
    }

    private init?(kind: String?, id: String) {
        guard !id.isEmpty, !id.contains("/") else { return nil }
        switch kind?.lowercased() {
        case "trial": self = .trial(id)
        case "project": self = .project(id)
        default: return nil
        }
    }
}
