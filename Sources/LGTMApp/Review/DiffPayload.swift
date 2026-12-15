import Foundation

/// What the page renders for one review; it is re-rendered only when `key` or `version` changes.
struct DiffDocument: Encodable, Equatable {
    var key: String
    var version: Int
    var patch: String?          // nil while the Conversation view shows before the diff has loaded
    var comments: [ReviewComment]
    var threads: DiffThreads
    var viewState: String?      // opaque JSON the page saved when the user last switched away
    var diffless: Bool?         // an inbox thread: its review threads don't lead into a diff

    var identity: String { "\(key)#\(version)" }
}

/// Conversation state the page updates in place, without re-rendering the diff.
struct DiffThreads: Encodable, Equatable {
    struct Message: Encodable, Equatable {
        var id: String
        var author: String          // "claude" or "you"
        var body: String
        var time: String
        var pending: Bool
        var commits: [String]
        var at: Date

        enum CodingKeys: String, CodingKey {
            case id, author, body, time, pending, commits
        }

        init(reply: ClaudeReply, index: Int) {
            id = "r\(index)"
            author = "claude"
            body = reply.body
            commits = reply.commits.map { String($0.prefix(8)) }
            pending = false
            at = reply.at ?? .distantFuture
            time = reply.at.map(Self.format) ?? ""
        }

        init(followUp: FollowUp) {
            id = followUp.id
            author = "you"
            body = followUp.text
            commits = []
            pending = followUp.sentAt == nil
            at = followUp.sentAt ?? followUp.createdAt
            time = Self.format(at)
        }

        func prefixed(_ prefix: String) -> Message {
            var message = self
            message.body = prefix + body
            return message
        }

        static func chronological(_ lhs: Message, _ rhs: Message) -> Bool {
            lhs.at < rhs.at
        }

        private static func format(_ date: Date) -> String {
            date.formatted(date: .abbreviated, time: .shortened)
        }
    }

    var key: String
    var comments: [ReviewComment]
    var threads: [String: [Message]]    // by ReviewComment.id
    var overall: [Message]
    var destination = ReviewDestination.claude.rawValue    // where pending comments go: "claude" or "github"
}

/// The title, description and metadata shown above the diff.
struct DiffHeader: Encodable, Equatable {
    struct Item: Encodable, Equatable {
        var text: String
        var url: String?
        var tone: String?       // "live" adds a green dot
        var linkTitle: String?  // a link after the text, posting `linkAction`
        var linkAction: String?
        var copy: String?       // clicking copies it, e.g. the branch in "branch → base"
        var avatar: String?     // an image before the text, e.g. the author's
        var minor: Bool?        // truncated first when the row runs out of room
    }

    var key: String
    var title: String
    var body: String
    var meta: [Item]
    var editNote: String?
    var number: String?         // "#16315", muted after the title
    var state: String?          // the pill before the metadata: open, draft, merged, closed or trial
    var editable: Bool?         // false hides Edit, when GitHub won't let the viewer change the title
    var hasConversation: Bool?  // false shows the description in Changes, the only view a trial without a draft has
}

/// One file of the rendered diff, as the page reports it.
struct DiffFile: Decodable, Hashable {
    var path: String
    var oldPath: String?
    var status: String          // A, M, D or R
    var adds: Int
    var dels: Int
}
