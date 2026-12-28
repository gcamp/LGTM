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
        /// Why GitHub wouldn't merge it now, nor any PR above it; nil when it would, or it is merged.
        var blocker: Blocker?

        var isOpen: Bool { state == "OPEN" }
    }

    enum Blocker: String, Codable, Hashable, Sendable {
        case closed, draft, conflicts, changesRequested, approvalRequired, behind, protected

        init?(state: String, isDraft: Bool, mergeable: String?, mergeStateStatus: String?, reviewDecision: String?) {
            switch (state, reviewDecision, mergeStateStatus) {
            case ("MERGED", _, _): return nil
            case ("CLOSED", _, _): self = .closed
            case _ where isDraft: self = .draft
            case _ where mergeable == "CONFLICTING", (_, _, "DIRTY"): self = .conflicts
            case (_, "CHANGES_REQUESTED", _): self = .changesRequested
            case (_, "REVIEW_REQUIRED", _): self = .approvalRequired
            case (_, _, "BEHIND"): self = .behind
            case (_, _, "BLOCKED"): self = .protected
            default: return nil
            }
        }
    }

    var number: Int
    var base: String
    var entries: [Entry]            // bottom first

    /// The GraphQL selection on a `PullRequest` that `Response` decodes.
    static let fields = """
        stack { number baseRefName entries(first: 50) { nodes { position pullRequest {
          number title state isDraft url headRefName headRefOid mergeable mergeStateStatus reviewDecision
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

    /// The PRs below `number` that keep it from merging, bottom first: a stack merges all or none, and GitHub's merge
    /// state for a PR says nothing of those below it.
    func blocked(below number: Int) -> [Entry] {
        guard let index = entries.firstIndex(where: { $0.number == number }) else { return [] }
        return entries[..<index].filter { $0.blocker != nil }
    }

    func slot(of number: Int) -> StackSlot? {
        position(of: number).map { StackSlot(number: self.number, position: $0, size: entries.count) }
    }

    /// "Blocked by #12, #13".
    static func blockedLabel(_ numbers: [Int]) -> String {
        "Blocked by " + numbers.map { "#\($0)" }.joined(separator: ", ")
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
                    var mergeable: String?
                    var mergeStateStatus: String?
                    var reviewDecision: String?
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
                          headRef: $0.headRefName, headOid: $0.headRefOid,
                          blocker: Blocker(
                            state: $0.state, isDraft: $0.isDraft, mergeable: $0.mergeable,
                            mergeStateStatus: $0.mergeStateStatus, reviewDecision: $0.reviewDecision))
                }
            }
            return PullRequestStack(number: number, base: baseRefName, entries: entries)
        }
    }
}
