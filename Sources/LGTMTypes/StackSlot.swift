/// Where a review sits in its stack, enough for a list row.
public struct StackSlot: Codable, Hashable, Sendable {
    /// GitHub's number for the stack; nil while it holds trials, which GitHub doesn't know.
    public var number: Int?
    /// 1 for the bottom one.
    public var position: Int
    public var size: Int

    public init(number: Int? = nil, position: Int, size: Int) {
        self.number = number
        self.position = position
        self.size = size
    }

    public var label: String { "\(position)/\(size)" }

    /// Moves each stack's items to where its first one sits, top first as GitHub lists them. `place` is nil for an item in
    /// no stack.
    public static func keepingTogether<Item>(_ items: [Item], place: (Item) -> (stack: String, position: Int)?) -> [Item] {
        var members: [String: [(item: Item, position: Int)]] = [:]
        for item in items {
            if let place = place(item) { members[place.stack, default: []].append((item, place.position)) }
        }
        var result: [Item] = []
        for item in items {
            guard let place = place(item) else {
                result.append(item)
                continue
            }
            // Taken out once placed, so the stack's other items add nothing.
            result += (members.removeValue(forKey: place.stack) ?? []).sorted { $0.position > $1.position }.map(\.item)
        }
        return result
    }
}
