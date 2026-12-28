import Foundation

/// A T3 Code thread, and the links that open it in each place.
public struct T3Thread: Codable, Hashable, Sendable {
    /// The T3 server that runs it, by its environment id.
    public var environmentId: String
    public var threadId: String

    public init(environmentId: String, threadId: String) {
        self.environmentId = environmentId
        self.threadId = threadId
    }

    /// Opens the thread in T3 Code on this Mac.
    public var macURL: URL? { path.flatMap { URL(string: "t3code://threads/\($0)") } }

    /// The link T3's Copy Thread makes. A phone opens it in T3 Code, or in Safari on T3's page without the app.
    public var phoneURL: URL? { path.flatMap { URL(string: "https://app.t3.codes/threads/\($0)") } }

    /// The thread's page on the T3 server at `origin`.
    public func pageURL(on origin: URL) -> URL? { path.flatMap { URL(string: "/\($0)", relativeTo: origin)?.absoluteURL } }

    /// `<environment>/<thread>`; thread ids hold a colon, so both are percent-encoded.
    private var path: String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let environment = environmentId.addingPercentEncoding(withAllowedCharacters: allowed),
              let thread = threadId.addingPercentEncoding(withAllowedCharacters: allowed)
        else { return nil }
        return "\(environment)/\(thread)"
    }
}
