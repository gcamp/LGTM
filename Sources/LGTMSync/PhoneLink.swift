import Foundation

/// An `lgtm://` link as the phone opens it. The Mac's trial and PR links name the review by its key there.
public enum PhoneLink: Hashable, Sendable {
    case review(String)
    /// The phone has no project page, so a project's link shows the list its section is in.
    case list
    case activity

    /// Reads `lgtm://review/<key>`, `trial/<id>`, `pr/<owner>/<name>/<number>`, `project/<id>` and `actions`.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == "lgtm", let host = url.host()?.lowercased() else { return nil }
        let segments = url.path(percentEncoded: false).split(separator: "/").map(String.init)
        switch (host, segments.count) {
        case ("review", 1): self = .review(segments[0])
        case ("trial", 1): self = .review("trial_" + segments[0])
        case ("pr", 3):
            guard let number = Int(segments[2]), number > 0 else { return nil }
            self = .review("\(segments[0])_\(segments[1])_\(number)")
        case ("project", 1): self = .list
        case ("actions", 0): self = .activity
        default: return nil
        }
    }
}
