import Foundation

/// Conversations as last fetched, a file each, so a PR opened after a relaunch shows at once while GitHub answers.
enum ConversationCache {
    struct Entry: Codable, Sendable {
        var conversation: PRConversation
        var fetchedAt: Date
    }

    /// Files not written for this long are dropped.
    static let lifetime: TimeInterval = 14 * 24 * 3600
    private static let folder = "Conversations"

    /// Nil when there is none, or when an older build wrote fields this one doesn't read.
    @concurrent static func load(_ subject: ConversationSubject) async -> Entry? {
        LaunchCache.load(Entry.self, from: file(subject))
    }

    @concurrent static func save(_ entry: Entry, for subject: ConversationSubject) async {
        LaunchCache.save(entry, as: file(subject))
    }

    @concurrent static func prune(now: Date = .now) async {
        LaunchCache.prune(folder, olderThan: now.addingTimeInterval(-lifetime))
    }

    /// GitHub names never hold a `~`, so two repos can't share a file.
    static func file(_ subject: ConversationSubject) -> String {
        let kind = switch subject {
        case .pullRequest: "pr"
        case .issue: "issue"
        }
        let repo = subject.ref.repo.lowercased().replacingOccurrences(of: "/", with: "~")
        return "\(folder)/\(kind)~\(repo)~\(subject.ref.number).json"
    }
}
