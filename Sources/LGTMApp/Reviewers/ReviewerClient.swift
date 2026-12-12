import Foundation

/// The `gh` invocations that change a PR's reviewers, kept pure so they can be checked without running them.
enum ReviewerCommands {
    static func add(_ logins: [String], number: Int, repo: String?) -> [String] {
        ["gh", "pr", "edit", "\(number)", "--add-reviewer", logins.joined(separator: ",")] + repoFlag(repo)
    }

    static func remove(_ logins: [String], number: Int, repo: String?) -> [String] {
        ["gh", "pr", "edit", "\(number)", "--remove-reviewer", logins.joined(separator: ",")] + repoFlag(repo)
    }

    /// Extra `gh pr create` arguments; none when nobody was chosen.
    static func createFlags(_ logins: [String]) -> [String] {
        logins.isEmpty ? [] : ["--reviewer", logins.joined(separator: ",")]
    }

    /// `union: true` keeps the other requests; asking someone who already reviewed re-requests them.
    static let rerequestMutation = """
        mutation($pr: ID!, $user: ID!) {
          requestReviews(input: {pullRequestId: $pr, userIds: [$user], union: true}) { clientMutationId }
        }
        """

    static func rerequest(pullRequestId: String, userId: String) -> [String] {
        ["gh", "api", "graphql", "-f", "query=\(rerequestMutation)", "-f", "pr=\(pullRequestId)", "-f", "user=\(userId)"]
    }

    static let idLookup = """
        query($owner: String!, $name: String!, $number: Int!, $login: String!) {
          repository(owner: $owner, name: $name) { pullRequest(number: $number) { id } }
          user(login: $login) { id }
        }
        """

    static func idLookup(_ ref: PullRequestRef, login: String) -> [String]? {
        guard let (owner, name) = ReviewerClient.split(ref.repo) else { return nil }
        return [
            "gh", "api", "graphql", "-f", "query=\(idLookup)", "-f", "owner=\(owner)", "-f", "name=\(name)",
            "-F", "number=\(ref.number)", "-f", "login=\(login)",
        ]
    }

    /// The command as one shell line, for dry runs.
    static func display(_ args: [String]) -> String {
        args.map(quoted).joined(separator: " ")
    }

    private static func quoted(_ arg: String) -> String {
        let flat = arg.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        guard flat.contains(where: { " '\"$(){}[]!".contains($0) }) else { return flat }
        return "'" + flat.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func repoFlag(_ repo: String?) -> [String] {
        repo.map { ["-R", $0] } ?? []
    }
}

/// Read-only lookups for the Add Reviewer popover: GitHub's suggestions, people and teams search, recent committers.
enum ReviewerClient {
    /// What GitHub knows about who could review a PR, plus its files for the maintainer search.
    struct PullRequestSuggestions: Sendable {
        var viewer: String
        var author: String?
        var suggested: [ReviewerCandidate]
        var files: [ChangedFile]
    }

    struct ChangedFile: Hashable, Sendable {
        var path: String
        var changes: Int
    }

    static let suggestionsQuery = """
        query($owner: String!, $name: String!, $number: Int!) {
          viewer { login }
          repository(owner: $owner, name: $name) {
            pullRequest(number: $number) {
              author { login }
              suggestedReviewers { isAuthor isCommenter reviewer { login name avatarUrl(size: 48) } }
              files(first: 100) { nodes { path additions deletions } }
            }
          }
        }
        """

    static func split(_ repo: String) -> (String, String)? {
        let parts = repo.split(separator: "/").map(String.init)
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    @concurrent static func pullRequestSuggestions(_ ref: PullRequestRef) async throws -> PullRequestSuggestions {
        guard let (owner, name) = split(ref.repo) else { throw GitHubError.graphQL("bad repo \(ref.repo)") }
        let output = try await Shell.run([
            "gh", "api", "graphql", "-f", "query=\(suggestionsQuery)", "-f", "owner=\(owner)", "-f", "name=\(name)",
            "-F", "number=\(ref.number)",
        ])
        return try parseSuggestions(Data(output.utf8))
    }

    static func parseSuggestions(_ data: Data) throws -> PullRequestSuggestions {
        let response = try JSONDecoder().decode(GraphQLResponse<SuggestionsPayload>.self, from: data)
        if let message = response.errors?.first?.message { throw GitHubError.graphQL(message) }
        guard let pr = response.data?.repository?.pullRequest else { throw GitHubError.graphQL("no such pull request") }
        let suggested = pr.suggestedReviewers.map { entry in
            ReviewerCandidate(
                login: entry.reviewer.login, name: entry.reviewer.name, avatarURL: entry.reviewer.avatarUrl,
                reason: entry.isCommenter ? "Commented on this PR" : entry.isAuthor ? "Wrote code this PR changes" : "Suggested by GitHub",
                source: .github)
        }
        let files = pr.files.nodes.map { ChangedFile(path: $0.path, changes: $0.additions + $0.deletions) }
        return PullRequestSuggestions(
            viewer: response.data?.viewer?.login ?? "", author: pr.author?.login, suggested: suggested, files: files)
    }

    @concurrent static func viewer() async throws -> String {
        try await Shell.run(["gh", "api", "user", "-q", ".login"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let usersQuery = """
        query($owner: String!, $name: String!, $q: String!) {
          repository(owner: $owner, name: $name) { assignableUsers(query: $q, first: 20) { nodes { login name avatarUrl(size: 48) } } }
        }
        """

    static let teamsQuery = """
        query($owner: String!, $q: String!) {
          organization(login: $owner) { teams(query: $q, first: 10) { nodes { combinedSlug name avatarUrl(size: 48) } } }
        }
        """

    @concurrent static func searchUsers(repo: String, query: String) async throws -> [ReviewerCandidate] {
        guard let (owner, name) = split(repo) else { return [] }
        let output = try await Shell.run([
            "gh", "api", "graphql", "-f", "query=\(usersQuery)", "-f", "owner=\(owner)", "-f", "name=\(name)", "-f", "q=\(query)",
        ])
        let response = try JSONDecoder().decode(GraphQLResponse<UsersPayload>.self, from: Data(output.utf8))
        return (response.data?.repository?.assignableUsers.nodes ?? []).map {
            ReviewerCandidate(login: $0.login, name: $0.name, avatarURL: $0.avatarUrl, source: .search)
        }
    }

    /// Throws for a personal repo or a token that can't read the org's teams.
    @concurrent static func searchTeams(org: String, query: String) async throws -> [ReviewerCandidate] {
        let output = try await Shell.run(["gh", "api", "graphql", "-f", "query=\(teamsQuery)", "-f", "owner=\(org)", "-f", "q=\(query)"])
        let response = try JSONDecoder().decode(GraphQLResponse<TeamsPayload>.self, from: Data(output.utf8))
        if let message = response.errors?.first?.message { throw GitHubError.graphQL(message) }
        guard let teams = response.data?.organization?.teams.nodes else { throw GitHubError.graphQL("no organization \(org)") }
        return teams.map {
            ReviewerCandidate(login: $0.combinedSlug, name: $0.name, avatarURL: $0.avatarUrl, isTeam: true, source: .search)
        }
    }

    // MARK: - Maintainers

    static let maintainerFileLimit = 10

    /// A commit on one of the changed files, by its GitHub author.
    struct FileCommit: Hashable, Sendable {
        var path: String
        var login: String
        var isBot: Bool
        var date: Date
    }

    /// Recent committers on the most-changed files, ranked; each labelled with the area they work in.
    @concurrent static func maintainers(repo: String, files: [ChangedFile], excluding: Set<String>) async -> [ReviewerCandidate] {
        let top = files.sorted { $0.changes > $1.changes }.prefix(maintainerFileLimit).map(\.path)
        let commits = await withTaskGroup(of: [FileCommit].self) { group in
            for path in top { group.addTask { (try? await fileCommits(repo: repo, path: path)) ?? [] } }
            var all: [FileCommit] = []
            for await batch in group { all += batch }
            return all
        }
        return rankMaintainers(commits, excluding: excluding, now: .now)
    }

    static func fileCommits(repo: String, path: String) async throws -> [FileCommit] {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?")
        let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        let output = try await Shell.run(["gh", "api", "repos/\(repo)/commits?path=\(encoded)&per_page=20"])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([RESTCommit].self, from: Data(output.utf8)).compactMap { commit in
            guard let author = commit.author else { return nil }
            return FileCommit(
                path: path, login: author.login, isBot: GitHubActor.isBot(login: author.login, typename: author.type),
                date: commit.commit.author.date)
        }
    }

    /// Recent commits weigh more: one this year counts 1, one three years ago a quarter.
    static func rankMaintainers(_ commits: [FileCommit], excluding: Set<String>, now: Date, limit: Int = 3) -> [ReviewerCandidate] {
        let excluded = Set(excluding.map { $0.lowercased() })
        var scores: [String: Double] = [:]
        var paths: [String: [String: Double]] = [:]
        for commit in commits where !commit.isBot && !excluded.contains(commit.login.lowercased()) {
            let years = max(0, now.timeIntervalSince(commit.date) / (365 * 86_400))
            let weight = 1 / (1 + years)
            scores[commit.login, default: 0] += weight
            paths[commit.login, default: [:]][commit.path, default: 0] += weight
        }
        let ranked = scores.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(limit)
        return ranked.map { login, _ in
            ReviewerCandidate(
                login: login, avatarURL: ReviewerCandidate.avatarURL(for: login),
                reason: "Maintains \(area(of: paths[login] ?? [:]))", source: .maintainer)
        }
    }

    /// The directory shared by the files someone touched, else the one they touched most; its last two levels.
    static func area(of weights: [String: Double]) -> String {
        let directories = weights.keys.map { $0.split(separator: "/").dropLast().map(String.init) }
        var common = directories.first ?? []
        for directory in directories.dropFirst() {
            common = zip(common, directory).prefix { $0 == $1 }.map(\.0)
        }
        if common.isEmpty, let top = weights.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key })?.key {
            common = top.split(separator: "/").dropLast().map(String.init)
            if common.isEmpty { return top }
        }
        return common.suffix(2).joined(separator: "/") + "/"
    }

    /// The node ids `requestReviews` needs, read-only.
    @concurrent static func ids(_ ref: PullRequestRef, login: String) async throws -> (pullRequest: String, user: String) {
        guard let args = ReviewerCommands.idLookup(ref, login: login) else { throw GitHubError.graphQL("bad repo \(ref.repo)") }
        let output = try await Shell.run(args)
        let response = try JSONDecoder().decode(GraphQLResponse<IDLookupPayload>.self, from: Data(output.utf8))
        guard let pullRequest = response.data?.repository?.pullRequest?.id, let user = response.data?.user?.id else {
            throw GitHubError.graphQL(response.errors?.first?.message ?? "no id for \(login)")
        }
        return (pullRequest, user)
    }
}

private struct GraphQLResponse<Payload: Decodable>: Decodable {
    struct Message: Decodable { var message: String }
    var data: Payload?
    var errors: [Message]?
}

private struct Connection<Element: Decodable>: Decodable { var nodes: [Element] }

private struct SuggestionsPayload: Decodable {
    struct Viewer: Decodable { var login: String }
    struct Repository: Decodable { var pullRequest: PullRequest? }
    struct PullRequest: Decodable {
        struct Author: Decodable { var login: String }
        struct Suggestion: Decodable {
            struct Reviewer: Decodable {
                var login: String
                var name: String?
                var avatarUrl: String?
            }
            var isAuthor: Bool
            var isCommenter: Bool
            var reviewer: Reviewer
        }
        struct File: Decodable {
            var path: String
            var additions: Int
            var deletions: Int
        }
        var author: Author?
        var suggestedReviewers: [Suggestion]
        var files: Connection<File>
    }
    var viewer: Viewer?
    var repository: Repository?
}

private struct UsersPayload: Decodable {
    struct User: Decodable {
        var login: String
        var name: String?
        var avatarUrl: String?
    }
    struct Repository: Decodable { var assignableUsers: Connection<User> }
    var repository: Repository?
}

private struct TeamsPayload: Decodable {
    struct Team: Decodable {
        var combinedSlug: String
        var name: String
        var avatarUrl: String?
    }
    struct Organization: Decodable { var teams: Connection<Team> }
    var organization: Organization?
}

private struct IDLookupPayload: Decodable {
    struct Node: Decodable { var id: String }
    struct Repository: Decodable { var pullRequest: Node? }
    var repository: Repository?
    var user: Node?
}

private struct RESTCommit: Decodable {
    struct Author: Decodable {
        var login: String
        var type: String?
    }
    struct Commit: Decodable {
        struct Signature: Decodable { var date: Date }
        var author: Signature
    }
    var author: Author?
    var commit: Commit
}
