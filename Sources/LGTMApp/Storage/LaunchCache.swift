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

    /// What the phone was last sent, so a launch only renders the reviews that changed since.
    static let published = "published.json"
    /// Everyone who can review in each repo, and the reviewers suggested for each head, for the phone.
    static let peopleFolder = "People"
    static let suggestionsFolder = "Suggestions"
    static let lifetime: TimeInterval = 14 * 24 * 3600

    /// When the running app was built, for what another build may write differently.
    static let build = Bundle.main.executableURL
        .flatMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }

    private static let folder = LGTMPaths.root.appendingPathComponent("Cache")

    static func load<Value: Decodable>(_ type: Value.Type, from name: String) -> Value? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func save(_ value: some Encodable, as name: String) {
        // Dates stay doubles: ISO-8601 would drop the sub-second part the transcript cache compares.
        guard let data = try? JSONEncoder().encode(value) else { return }
        let file = folder.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    /// Deletes the files of one of the cache's own subfolders last written before `date`.
    static func prune(_ subfolder: String, olderThan date: Date) {
        let files = try? FileManager.default.contentsOfDirectory(
            at: folder.appendingPathComponent(subfolder), includingPropertiesForKeys: [.contentModificationDateKey])
        for file in files ?? [] {
            guard let written = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  written < date else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
