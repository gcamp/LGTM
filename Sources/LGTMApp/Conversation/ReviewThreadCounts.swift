import Foundation
import LGTMCore
import Synchronization

/// How many review threads each PR had when GitHub last said. GitHub prices the conversation query by the pages it asks
/// for, and each thread's comments and their reactions multiply them, so asking for every PR's 100 threads cost 52 points.
enum ReviewThreadCounts {
    static let maxPage = 100
    /// Room for threads a new review adds before the count catches up, so it rarely takes a second fetch.
    static let slack = 5
    /// Counts of PRs not seen for this long are dropped.
    static let lifetime: TimeInterval = 30 * 24 * 3600

    struct Entry: Codable, Equatable {
        var count: Int
        var noted: Date
    }

    /// Loaded from the launch cache on first use, so the prefetch at launch doesn't ask for 100 threads per PR.
    private static let entries = Mutex<[String: Entry]?>(nil)

    /// Threads to ask for: the last count with room for new ones, or GitHub's page maximum when unknown.
    static func page(for ref: PullRequestRef) -> Int {
        page(forCount: entries.withLock { entries in loaded(&entries)[key(ref)]?.count })
    }

    static func page(forCount count: Int?) -> Int {
        count.map { min(maxPage, $0 + slack) } ?? maxPage
    }

    static func note(_ counts: [PullRequestRef: Int], now: Date = .now) {
        let changed: [String: Entry]? = entries.withLock { entries in
            var all = loaded(&entries)
            let before = all
            for (ref, count) in counts { all[key(ref)] = Entry(count: count, noted: now) }
            all = all.filter { now.timeIntervalSince($0.value.noted) < lifetime }
            entries = all
            // Only a new count is worth a write; refreshed dates can wait for the next one.
            return before.mapValues(\.count) == all.mapValues(\.count) ? nil : all
        }
        if let changed { LaunchCache.save(changed, as: LaunchCache.reviewThreadCounts) }
    }

    private static func loaded(_ entries: inout [String: Entry]?) -> [String: Entry] {
        if let entries { return entries }
        let cached = LaunchCache.load([String: Entry].self, from: LaunchCache.reviewThreadCounts) ?? [:]
        entries = cached
        return cached
    }

    private static func key(_ ref: PullRequestRef) -> String {
        "\(ref.repo.lowercased())#\(ref.number)"
    }
}
