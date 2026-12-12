import Foundation

/// A PR of the user's merged in the last two weeks, for the project page's Merged section.
struct MergedPR: Hashable, Identifiable, Sendable {
    var pr: RemotePR
    var mergedAt: Date
    var id: String { pr.id }
}

/// The user's recently merged PRs, one search shared by every project page for a few minutes.
@MainActor
enum RecentMerges {
    static let window: TimeInterval = 14 * 24 * 3600
    static let cacheLifetime: TimeInterval = 300

    private static var cached: (at: Date, prs: [MergedPR])?

    private static let graphQL = """
        query($q: String!) {
          search(query: $q, type: ISSUE, first: 100) {
            nodes { ... on PullRequest { number title url headRefName mergedAt repository { nameWithOwner } } }
          }
        }
        """

    static func load(now: Date = .now) async -> [MergedPR] {
        if let cached, now.timeIntervalSince(cached.at) < cacheLifetime { return cached.prs }
        let since = now.addingTimeInterval(-window).formatted(.iso8601.year().month().day())
        let query = "is:pr is:merged author:@me merged:>=\(since) sort:updated-desc"
        guard let output = try? await Shell.run(["gh", "api", "graphql", "-f", "query=\(graphQL)", "-f", "q=\(query)"]),
              let prs = try? parse(Data(output.utf8)) else { return cached?.prs ?? [] }
        cached = (now, prs)
        return prs
    }

    /// After a merge from PRDesk, so the next project page shows it.
    static func invalidate() {
        cached = nil
    }

    nonisolated static func parse(_ data: Data) throws -> [MergedPR] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let response = try decoder.decode(SearchResponse.self, from: data)
        return (response.data?.search.nodes ?? []).compactMap(\.merged).sorted { $0.mergedAt > $1.mergedAt }
    }
}

private struct SearchResponse: Decodable {
    struct Payload: Decodable { var search: Search }
    struct Search: Decodable { var nodes: [Node] }
    struct Node: Decodable {
        struct Repository: Decodable { var nameWithOwner: String }
        var number: Int?
        var title: String?
        var url: URL?
        var headRefName: String?
        var mergedAt: Date?
        var repository: Repository?

        var merged: MergedPR? {
            guard let number, let title, let url, let headRefName, let mergedAt, let repository else { return nil }
            let pr = RemotePR(
                repo: repository.nameWithOwner, number: number, title: title, url: url, headRef: headRefName, isDraft: false,
                section: .readyToMerge, updatedAt: mergedAt)
            return MergedPR(pr: pr, mergedAt: mergedAt)
        }
    }
    var data: Payload?
}
