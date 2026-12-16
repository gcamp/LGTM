import Foundation

/// A GitHub stack: PRs that each build on the one below, merged bottom-up into `base`.
struct PullRequestStack: Codable, Hashable, Sendable {
    struct Entry: Codable, Hashable, Sendable {
        var number: Int
        var title: String
        var state: String           // OPEN, MERGED or CLOSED
        var isDraft: Bool
        var url: String
        var headRef: String
        var headOid: String?

        var isOpen: Bool { state == "OPEN" }
    }

    var number: Int
    var base: String
    var entries: [Entry]            // bottom first

    /// The GraphQL selection on a `PullRequest` that `Response` decodes.
    static let fields = """
        stack { number baseRefName entries(first: 50) { nodes { position pullRequest {
          number title state isDraft url headRefName headRefOid
        } } } }
        """

    /// 1 for the bottom PR.
    func position(of number: Int) -> Int? {
        entries.firstIndex { $0.number == number }.map { $0 + 1 }
    }

    /// The open PRs below `number`, which GitHub merges with it, bottom first.
    func openBelow(_ number: Int) -> [Entry] {
        guard let index = entries.firstIndex(where: { $0.number == number }) else { return [] }
        return entries[..<index].filter(\.isOpen)
    }

    /// What merging `number` merges, bottom first: the open PRs below it and itself.
    func mergeRange(upTo number: Int) -> [Entry] {
        guard let entry = entries.first(where: { $0.number == number }) else { return [] }
        return openBelow(number) + [entry]
    }

    /// `stack` as `fields` asks for it; nil for a PR in no stack.
    struct Response: Decodable, Sendable {
        struct Entries: Decodable, Sendable {
            struct Node: Decodable, Sendable {
                struct PullRequest: Decodable, Sendable {
                    var number: Int
                    var title: String
                    var state: String
                    var isDraft: Bool
                    var url: String
                    var headRefName: String
                    var headRefOid: String?
                }
                var position: Int
                var pullRequest: PullRequest?
            }
            var nodes: [Node]
        }
        var number: Int
        var baseRefName: String
        var entries: Entries

        var stack: PullRequestStack {
            let entries = self.entries.nodes.sorted { $0.position < $1.position }.compactMap { node in
                node.pullRequest.map {
                    Entry(number: $0.number, title: $0.title, state: $0.state, isDraft: $0.isDraft, url: $0.url,
                          headRef: $0.headRefName, headOid: $0.headRefOid)
                }
            }
            return PullRequestStack(number: number, base: baseRefName, entries: entries)
        }
    }
}

/// Where a listed PR sits in its stack, enough for the sidebar.
struct StackSlot: Codable, Hashable, Sendable {
    var number: Int
    var position: Int
    var size: Int

    var label: String { "\(position)/\(size)" }
}

extension ProjectMembership {
    /// Moves each stack's PRs to where its first one sits, top first as GitHub lists them.
    static func keepingStacksTogether(_ items: [ProjectItem]) -> [ProjectItem] {
        var members: [String: [ProjectItem]] = [:]
        for item in items {
            if let key = stackKey(item) { members[key, default: []].append(item) }
        }
        var placed: Set<String> = []
        var result: [ProjectItem] = []
        for item in items {
            guard let key = stackKey(item) else {
                result.append(item)
                continue
            }
            guard placed.insert(key).inserted else { continue }
            result += (members[key] ?? []).sorted { stackPosition($0) > stackPosition($1) }
        }
        return result
    }

    private static func stackKey(_ item: ProjectItem) -> String? {
        guard case .pullRequest(let pr) = item, let stack = pr.stack else { return nil }
        return "\(pr.repo.lowercased())#\(stack.number)"
    }

    private static func stackPosition(_ item: ProjectItem) -> Int {
        guard case .pullRequest(let pr) = item else { return 0 }
        return pr.stack?.position ?? 0
    }
}
