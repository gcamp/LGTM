import Foundation

/// An `lgtm://` link that opens a trial or a project in the app, for agents to hand the user.
public enum DeepLink: Hashable, Sendable {
    case trial(TrialID)
    case project(ProjectID)

    public static let scheme = "lgtm"

    public var url: URL {
        let (kind, id) = switch self {
        case .trial(let id): ("trial", id)
        case .project(let id): ("project", id)
        }
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = kind
        components.path = "/" + id
        return components.url!
    }

    /// Reads `lgtm://trial/<id>` or `lgtm://project/<id>`.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        let id = String(components.path.drop { $0 == "/" })
        guard !id.isEmpty, !id.contains("/") else { return nil }
        switch components.host?.lowercased() {
        case "trial": self = .trial(id)
        case "project": self = .project(id)
        default: return nil
        }
    }
}
