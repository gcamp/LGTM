import Foundation

/// A shared shipping goal, within one project or among unassigned reviews. Members are trial IDs or canonical PR keys.
public struct ReviewGroup: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var projectID: String?
    public var name: String
    public var members: [String]

    /// Keep members beside the first one in the current sort, preserving their relative order.
    public static func ordered<Item>(_ items: [Item], groups: [ReviewGroup], key: (Item) -> String) -> [Item] {
        guard !groups.isEmpty else { return items }
        var membership: [String: UUID] = [:]
        for group in groups {
            for member in group.members { membership[member] = group.id }
        }
        var buckets: [[Item]] = []
        var positions: [UUID: Int] = [:]
        for item in items {
            if let id = membership[key(item)] {
                if let index = positions[id] {
                    buckets[index].append(item)
                    continue
                }
                positions[id] = buckets.count
            }
            buckets.append([item])
        }
        return buckets.flatMap { $0 }
    }

    public init(id: UUID = UUID(), projectID: String? = nil, name: String, members: [String]) {
        self.id = id
        self.projectID = projectID
        self.name = name
        self.members = members
    }
}
