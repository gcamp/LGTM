import Foundation

/// The sidebar's search: every word must appear in a row's title, branch, repo or `owner/repo#n`, or its project's name.
public struct SidebarSearch: Equatable, Sendable {
    private let words: [String]

    public init(_ query: String) {
        words = query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    public var isActive: Bool { !words.isEmpty }

    public func matches(_ fields: [String]) -> Bool {
        words.allSatisfy { word in fields.contains { $0.localizedCaseInsensitiveContains(word) } }
    }
}
