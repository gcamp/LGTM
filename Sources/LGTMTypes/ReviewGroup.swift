import Foundation

/// Trials and PRs with one goal that ship together. Always inside one project, or outside all of them.
public struct ReviewGroup: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    /// As saved, trial ids and `PullRequestRef.key`s; as a list shows it, the keys of the rows it holds there.
    public var members: [String]

    public init(id: UUID = UUID(), name: String, members: [String]) {
        self.id = id
        self.name = name
        self.members = members
    }
}

/// A row of a review list: a review, or a group with its reviews under it.
public enum ReviewListRow<Item: Identifiable>: Identifiable {
    case item(Item)
    case group(ReviewGroup, [Item])

    public enum ID: Hashable {
        case item(Item.ID)
        case group(ReviewGroup.ID)
    }

    public var id: ID {
        switch self {
        case .item(let item): .item(item.id)
        case .group(let group, _): .group(group.id)
        }
    }
}

extension ReviewGroup {
    /// A section's lists, top to bottom, as rows. A group sits where its first member was, in the first list that has
    /// one; members in a later list, such as snoozed ones, stay plain rows there.
    public static func rows<Item>(_ lists: [[Item]], groups: [ReviewGroup], key: (Item) -> String) -> [[ReviewListRow<Item>]] {
        let holders = holders(groups)
        var placed: Set<ReviewGroup.ID> = []
        return lists.map { items in
            var gathered: [ReviewGroup.ID: [Item]] = [:]
            for item in items {
                if let group = holders[key(item)], !placed.contains(group.id) { gathered[group.id, default: []].append(item) }
            }
            var rows: [ReviewListRow<Item>] = []
            for item in items {
                guard let group = holders[key(item)], let members = gathered[group.id] else {
                    rows.append(.item(item))
                    continue
                }
                if placed.insert(group.id).inserted { rows.append(.group(group, members)) }
            }
            return rows
        }
    }

    /// The `waiting` reviews to keep out of the folded tail because their group has one in `shown`: it ships as one.
    public static func companions(of shown: [String], among waiting: [String], groups: [ReviewGroup]) -> Set<String> {
        let holders = holders(groups)
        let active = Set(shown.compactMap { holders[$0]?.id })
        return Set(waiting.filter { key in holders[key].map { active.contains($0.id) } ?? false })
    }

    private static func holders(_ groups: [ReviewGroup]) -> [String: ReviewGroup] {
        Dictionary(groups.flatMap { group in group.members.map { ($0, group) } }) { first, _ in first }
    }
}

/// How far a group is from shipping.
public struct ShipProgress: Codable, Hashable, Sendable {
    public var total: Int
    /// Trials and drafts, which Smart Publish would publish.
    public var unpublished: Int
    public var ready: Int

    public init(total: Int, unpublished: Int, ready: Int) {
        self.total = total
        self.unpublished = unpublished
        self.ready = ready
    }

    public var isReady: Bool { total > 0 && ready == total }

    public var label: String {
        if isReady { return "Ready to merge" }
        if unpublished == total { return "\(total) to publish" }
        if unpublished > 0 { return "\(total - unpublished) of \(total) published" }
        return "\(ready) of \(total) ready to merge"
    }

    /// What its Smart Publish command does now: with everything published, only the PRs' descriptions are left to link.
    public var publishTitle: String { unpublished > 0 ? "Smart Publish…" : "Link PR Descriptions…" }
    /// Linking needs two PRs.
    public var canPublish: Bool { total > 1 }

    /// What Smart Deploy does with `ready` of `total` reviews, on both devices. Deploying one alone is plain Deploy.
    public static func deploySummary(ready: Int, of total: Int) -> String {
        if ready < 2 { return "Smart Deploy needs at least two PRs ready to deploy." }
        let what = ready == total ? "these \(total) PRs" : "the ready ones, \(ready) of these \(total),"
        return "Claude deploys \(what) in the order they need and follows each rollout."
    }
}
