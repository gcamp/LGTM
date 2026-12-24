import Foundation

/// A link that opens a trial, a project or a PR's review in the app, for agents to hand the user.
public enum DeepLink: Hashable, Sendable {
    case trial(TrialID)
    case project(ProjectID)
    case pullRequest(PullRequestRef)

    public static let scheme = "lgtm"
    /// The loopback port the app serves `webURL` on.
    public static let port: UInt16 = 47817

    /// The kind, then the segments that name it: `pr/<owner>/<name>/<number>` for a PR.
    private var segments: [String] {
        switch self {
        case .trial(let id): ["trial", id]
        case .project(let id): ["project", id]
        case .pullRequest(let ref): ["pr"] + ref.repo.split(separator: "/").map(String.init) + [String(ref.number)]
        }
    }

    public var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = segments[0]
        components.path = "/" + segments.dropFirst().joined(separator: "/")
        return components.url!
    }

    /// The same link over http, which chat apps that only open web links (T3) still follow.
    public var webURL: URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(Self.port)
        components.path = "/" + segments.joined(separator: "/")
        return components.url!
    }

    /// The link to hand the user: through the paired relay, which opens the phone and the Mac, or else `webURL`.
    public func sharedURL(relay: URL? = LinkRelay.current) -> URL {
        guard let relay else { return webURL }
        return segments.reduce(relay.appending(path: "open")) { $0.appending(path: $1) }
    }

    /// Reads `lgtm://trial/<id>`, `lgtm://project/<id>` or `lgtm://pr/<owner>/<name>/<number>`.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host, components.path.hasPrefix("/")
        else { return nil }
        self.init(segments: [host] + components.path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init))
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
        guard components.path.hasPrefix("/") else { return nil }
        self.init(segments: components.path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init))
    }

    private init?(segments: [String]) {
        guard !segments.contains(where: \.isEmpty) else { return nil }
        switch (segments[0].lowercased(), segments.count) {
        case ("trial", 2): self = .trial(segments[1])
        case ("project", 2): self = .project(segments[1])
        case ("pr", 4):
            guard let number = Int(segments[3]), number > 0 else { return nil }
            self = .pullRequest(PullRequestRef(repo: segments[1] + "/" + segments[2], number: number))
        default: return nil
        }
    }
}
