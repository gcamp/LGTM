import Foundation

/// A repo's main checkout on the Mac, where a new thread can start.
public struct Checkout: Codable, Hashable, Sendable, Identifiable {
    public var name: String     // "owner/name", or the folder's name without a GitHub origin
    public var path: String
    public var id: String { path }

    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }
}

/// Where a project's new thread can start: the repos it already touches, then the ones other work uses.
public struct ThreadCheckouts: Hashable, Sendable {
    public var own: [Checkout]
    public var others: [Checkout]

    public init(own: [Checkout], all: [Checkout]) {
        self.own = own
        let taken = Set(own.map(\.path))
        others = all.filter { !taken.contains($0.path) }.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    /// The project's most recently active repo; a project without one leaves the choice to the user.
    public var preferred: Checkout? { own.first }

    public func checkout(at path: String?) -> Checkout? {
        (own + others).first { $0.path == path }
    }
}

extension RemoteIndex {
    /// Nil for loose reviews, and from a Mac that can't start one.
    public func threadCheckouts(for section: Section) -> ThreadCheckouts? {
        guard section.projectID != nil, let own = section.checkouts else { return nil }
        return ThreadCheckouts(own: own, all: checkouts ?? [])
    }
}
