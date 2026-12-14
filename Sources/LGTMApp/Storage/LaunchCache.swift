import Foundation

/// What the sidebar needs before GitHub and the transcripts answer, kept in files beside the database so writing it
/// doesn't wake the database's change observers.
enum LaunchCache {
    /// The PRs GitHub's last poll returned, before handled marks are applied.
    static let openPullRequests = "open-pull-requests.json"
    /// The GitHub notification threads the last inbox poll listed, with their details.
    static let inbox = "inbox.json"
    /// What each Claude transcript said when last scanned, so launch only rescans those that changed.
    static let transcriptFacts = "transcript-facts.json"
    /// Each PR's review thread count, which sizes its conversation query.
    static let reviewThreadCounts = "review-thread-counts.json"

    private static let folder = LGTMPaths.root.appendingPathComponent("Cache")

    static func load<Value: Decodable>(_ type: Value.Type, from name: String) -> Value? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func save(_ value: some Encodable, as name: String) {
        // Dates stay doubles: ISO-8601 would drop the sub-second part the transcript cache compares.
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: folder.appendingPathComponent(name), options: .atomic)
    }
}
