import Foundation

/// The newest comment or review someone left on the user's PR that the user hasn't answered.
struct PRFeedback: Codable, Hashable, Sendable {
    var login: String
    var at: Date

    /// A comment or review; a bare approval asks nothing of the author.
    struct Remark: Hashable {
        var actor: GitHubActor
        var at: Date
        var isBareApproval = false
    }

    /// The author answers all of it by commenting or committing, and a reviewer takes theirs back with a bare approval.
    static func unanswered(in remarks: [Remark], author: String?, lastCommit: Date?) -> PRFeedback? {
        let answered = (remarks.filter { $0.actor.login == author }.map(\.at) + [lastCommit ?? .distantPast]).max() ?? .distantPast
        let others = remarks.filter { $0.actor.login != author && !$0.actor.isBot }
        let latest = Dictionary(others.map { ($0.actor.login, $0) }, uniquingKeysWith: { $1.at > $0.at ? $1 : $0 }).values
        return latest.filter { !$0.isBareApproval && $0.at > answered }.max { $0.at < $1.at }
            .map { PRFeedback(login: $0.actor.login, at: $0.at) }
    }
}

extension PRConversation {
    /// Whether the author commented or anyone committed since `feedback`.
    func answers(_ feedback: PRFeedback) -> Bool {
        items.contains { item in
            switch item.kind {
            case .commits: item.commits.contains { $0.at > feedback.at }
            case .comment, .review, .threadComments:
                (item.actor?.login == author?.login && item.at > feedback.at)
                    || item.threads.flatMap(\.comments).contains { $0.author.login == author?.login && $0.at > feedback.at }
            default: false
            }
        }
    }
}
