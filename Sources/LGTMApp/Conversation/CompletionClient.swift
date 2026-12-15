import Foundation

/// Comment-box completion (`@` mentions, `#` issues) and inspector lookups (labels, assignees), read-only.
extension ConversationClient {
    static let labelsQuery = """
        query($owner: String!, $name: String!) {
          repository(owner: $owner, name: $name) { labels(first: 100, orderBy: {field: NAME, direction: ASC}) {
            nodes { id name color description }
          } }
        }
        """

    static let assignableQuery = """
        query($owner: String!, $name: String!, $q: String!) {
          viewer { id login avatarUrl(size: 48) }
          repository(owner: $owner, name: $name) { assignableUsers(query: $q, first: 20) { nodes { id login name avatarUrl(size: 48) } } }
        }
        """

    static let mentionableQuery = """
        query($owner: String!, $name: String!, $q: String!) {
          repository(owner: $owner, name: $name) { mentionableUsers(query: $q, first: 8) { nodes { login name avatarUrl(size: 48) } } }
        }
        """

    /// Who an `@` in a comment can name, matching `query` by login or name.
    @concurrent static func mentionable(repo: String, query: String) async throws -> [MentionCandidate] {
        try parseMentionable(await GraphQL.run(mentionableQuery, repo: repo, ["q": query]))
    }

    static func parseMentionable(_ data: Data) throws -> [MentionCandidate] {
        let payload = try GraphQL.decode(ConversationResponse.MentionablePayload.self, from: data)
        return (payload?.repository?.mentionableUsers.nodes ?? []).map {
            MentionCandidate(login: $0.login, name: $0.name, avatarURL: $0.avatarUrl)
        }
    }

    static let issueFields = "__typename ... on Issue { number title state stateReason } ... on PullRequest { number title state isDraft }"
    static let issueSearchQuery = """
        query($q: String!) { search(type: ISSUE, query: $q, first: 8) { nodes { \(issueFields) } } }
        """
    static let issueByNumberQuery = """
        query($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) { issueOrPullRequest(number: $number) { \(issueFields) } }
        }
        """

    /// What a `#` in a comment can name: the repo's issues and pull requests matching `query`, or the recently updated
    /// ones; a number typed in full comes first.
    @concurrent static func referable(repo: String, query: String) async throws -> [IssueCandidate] {
        let search = query.isEmpty ? "repo:\(repo) sort:updated-desc" : "repo:\(repo) \(query)"
        async let found = GraphQL.run(issueSearchQuery, ["q": search])
        var exact: [IssueCandidate] = []
        if let number = Int(query), number > 0,
           let data = try? await GraphQL.run(issueByNumberQuery, repo: repo, ["number": number]) {
            exact = (try? parseIssueByNumber(data)) ?? []
        }
        let matches = try parseIssueSearch(try await found)
        return exact + matches.filter { !exact.contains($0) }
    }

    static func parseIssueSearch(_ data: Data) throws -> [IssueCandidate] {
        let payload = try GraphQL.decode(ConversationResponse.IssueSearchPayload.self, from: data)
        return (payload?.search.nodes ?? []).compactMap(\.candidate)
    }

    static func parseIssueByNumber(_ data: Data) throws -> [IssueCandidate] {
        let payload = try GraphQL.decode(ConversationResponse.IssueByNumberPayload.self, from: data)
        return [payload?.repository?.issueOrPullRequest?.candidate].compactMap { $0 }
    }

    /// Every label the repo has, by name.
    @concurrent static func labels(repo: String) async throws -> [PRLabel] {
        let payload = try await GraphQL.query(ConversationResponse.LabelsPayload.self, labelsQuery, repo: repo)
        return (payload?.repository?.labels.nodes ?? []).map {
            PRLabel(name: $0.name, color: $0.color, id: $0.id, description: $0.description)
        }
    }

    /// People who can be assigned matching `query`, the viewer first.
    @concurrent static func assignable(repo: String, query: String) async throws -> [GitHubActor] {
        let payload = try await GraphQL.query(ConversationResponse.AssignablePayload.self, assignableQuery, repo: repo, ["q": query])
        var users = (payload?.repository?.assignableUsers.nodes ?? []).map {
            GitHubActor(login: $0.login, isBot: false, avatarURL: $0.avatarUrl, id: $0.id)
        }
        if let viewer = payload?.viewer, query.isEmpty || viewer.login.localizedCaseInsensitiveContains(query) {
            users.removeAll { $0.login == viewer.login }
            users.insert(GitHubActor(login: viewer.login, isBot: false, avatarURL: viewer.avatarUrl, id: viewer.id), at: 0)
        }
        return users
    }
}

extension ConversationResponse {
    struct LabelsPayload: Decodable {
        struct Repository: Decodable { var labels: Connection<Subject.Label> }
        var repository: Repository?
    }

    struct AssignablePayload: Decodable {
        struct User: Decodable {
            var id: String
            var login: String
            var name: String?
            var avatarUrl: String?
        }
        struct Repository: Decodable { var assignableUsers: Connection<User> }
        var viewer: User?
        var repository: Repository?
    }

    struct MentionablePayload: Decodable {
        struct User: Decodable {
            var login: String
            var name: String?
            var avatarUrl: String?
        }
        struct Repository: Decodable { var mentionableUsers: Connection<User> }
        var repository: Repository?
    }

    /// An `Issue` or `PullRequest` node, read into what a `#` suggestion shows.
    struct IssueNode: Decodable {
        var __typename: String
        var number: Int?
        var title: String?
        var state: String?
        var stateReason: String?
        var isDraft: Bool?

        var candidate: IssueCandidate? {
            guard let number, let title, let state else { return nil }
            let isIssue = __typename == "Issue"
            let shown = switch state {
            case "MERGED": "merged"
            case "CLOSED" where isIssue: stateReason == "COMPLETED" || stateReason == nil ? "completed" : "not-planned"
            case "CLOSED": "closed"
            default: isDraft == true ? "draft" : "open"
            }
            return IssueCandidate(number: number, title: title, state: shown, isIssue: isIssue)
        }
    }

    struct IssueSearchPayload: Decodable {
        var search: Connection<IssueNode>
    }

    struct IssueByNumberPayload: Decodable {
        struct Repository: Decodable { var issueOrPullRequest: IssueNode? }
        var repository: Repository?
    }
}
