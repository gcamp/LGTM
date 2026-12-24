import Foundation

/// The `gh` invocations that change a PR's reviewers, kept pure so they can be checked without running them.
enum ReviewerCommands {
    static func add(_ logins: [String], number: Int, repo: String?) -> [String] {
        ["gh", "pr", "edit", "\(number)", "--add-reviewer", logins.joined(separator: ",")] + GitHubRepo.flag(repo)
    }

    static func remove(_ logins: [String], number: Int, repo: String?) -> [String] {
        ["gh", "pr", "edit", "\(number)", "--remove-reviewer", logins.joined(separator: ",")] + GitHubRepo.flag(repo)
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
        GraphQL.arguments(rerequestMutation, ["pr": pullRequestId, "user": userId])
    }

    static let idLookupQuery = """
        query($owner: String!, $name: String!, $number: Int!, $login: String!) {
          repository(owner: $owner, name: $name) { pullRequest(number: $number) { id } }
          user(login: $login) { id }
        }
        """
}

/// Read-only lookups for the Add Reviewer picker: GitHub's suggestions, people and teams search, recent committers.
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

    @concurrent static func pullRequestSuggestions(_ ref: PullRequestRef) async throws -> PullRequestSuggestions {
        try parseSuggestions(await GraphQL.pullRequest(suggestionsQuery, repo: ref.repo, number: ref.number))
    }

    static func parseSuggestions(_ data: Data) throws -> PullRequestSuggestions {
        let payload = try GraphQL.decode(SuggestionsPayload.self, from: data)
        guard let pr = payload?.repository?.pullRequest else { throw GitHubError.graphQL("no such pull request") }
        let suggested = pr.suggestedReviewers.map { entry in
            ReviewerCandidate(
                login: entry.reviewer.login, name: entry.reviewer.name, avatarURL: entry.reviewer.avatarUrl,
                reason: entry.isCommenter ? "Commented on this PR" : entry.isAuthor ? "Wrote code this PR changes" : "Suggested by GitHub",
                source: .github)
        }
        let files = pr.files.nodes.map { ChangedFile(path: $0.path, changes: $0.additions + $0.deletions) }
        return PullRequestSuggestions(
            viewer: payload?.viewer?.login ?? "", author: pr.author?.login, suggested: suggested, files: files)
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
        query($owner: String!, $q: String!, $limit: Int!) {
          organization(login: $owner) { teams(query: $q, first: $limit) { nodes { combinedSlug name avatarUrl(size: 48) } } }
        }
        """

    @concurrent static func searchUsers(repo: String, query: String) async throws -> [ReviewerCandidate] {
        let payload = try await GraphQL.query(UsersPayload.self, usersQuery, repo: repo, ["q": query])
        return (payload?.repository?.assignableUsers.nodes ?? []).map {
            ReviewerCandidate(login: $0.login, name: $0.name, avatarURL: $0.avatarUrl, source: .search)
        }
    }

    static let allUsersQuery = """
        query($owner: String!, $name: String!, $after: String) {
          viewer { login }
          repository(owner: $owner, name: $name) {
            assignableUsers(first: 100, after: $after) { nodes { login name avatarUrl(size: 48) } pageInfo { hasNextPage endCursor } }
          }
        }
        """

    /// Past this a repo's people are cut off: the list goes to the phone whole.
    static let allUsersPageLimit = 10

    @concurrent static func allUsers(repo: String) async throws -> (viewer: String?, users: [ReviewerCandidate]) {
        var users: [ReviewerCandidate] = []
        var viewer: String?
        var after: String?
        for _ in 0..<allUsersPageLimit {
            let variables: GraphQL.Variables = after.map { ["after": $0] } ?? [:]
            let payload = try await GraphQL.query(AllUsersPayload.self, allUsersQuery, repo: repo, variables)
            guard let page = payload?.repository?.assignableUsers else { throw GitHubError.graphQL("no repository \(repo)") }
            viewer = payload?.viewer?.login
            users += page.nodes.map {
                ReviewerCandidate(login: $0.login, name: $0.name, avatarURL: $0.avatarUrl, source: .search)
            }
            guard page.pageInfo.hasNextPage, let cursor = page.pageInfo.endCursor else { break }
            after = cursor
        }
        return (viewer, users)
    }

    /// Throws for a personal repo or a token that can't read the org's teams. A typed "org/" prefix is dropped:
    /// GitHub matches teams by name and slug only.
    @concurrent static func searchTeams(org: String, query: String, limit: Int = 10) async throws -> [ReviewerCandidate] {
        let query = query.split(separator: "/", maxSplits: 1).last.map(String.init) ?? query
        let payload = try await GraphQL.query(TeamsPayload.self, teamsQuery, ["owner": org, "q": query, "limit": limit])
        guard let teams = payload?.organization?.teams.nodes else { throw GitHubError.graphQL("no organization \(org)") }
        return teams.map {
            ReviewerCandidate(login: $0.combinedSlug, name: $0.name, avatarURL: $0.avatarUrl, isTeam: true, source: .search)
        }
    }

    /// GitHub's answer for a personal account: it has no teams to search, ever.
    static func isNotAnOrganization(_ error: Error) -> Bool {
        let notFound = "Could not resolve to an Organization"
        switch error {
        case GitHubError.graphQL(let message): return message.contains(notFound)
        // gh exits non-zero when the response carries errors, so it usually arrives as a Shell failure.
        case let failure as Shell.Failure: return failure.stderr.contains(notFound)
        default: return false
        }
    }

    // MARK: - Maintainers

    static let maintainerFileLimit = 10
    /// For suggestions sent to the phone ahead of need: each file is a request.
    static let phoneMaintainerFileLimit = 3

    /// A commit on one of the changed files, by its GitHub author.
    struct FileCommit: Hashable, Sendable {
        var path: String
        var login: String
        var isBot: Bool
        var date: Date
    }

    /// Recent committers on the most-changed files, ranked; each labelled with the area they work in.
    @concurrent static func maintainers(
        repo: String, files: [ChangedFile], excluding: Set<String>, fileLimit: Int = maintainerFileLimit
    ) async -> [ReviewerCandidate] {
        let top = files.sorted { $0.changes > $1.changes }.prefix(fileLimit).map(\.path)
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
        return try StateCoding.decoder().decode([RESTCommit].self, from: Data(output.utf8)).compactMap { commit in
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
        let payload = try await GraphQL.query(
            IDLookupPayload.self, ReviewerCommands.idLookupQuery, repo: ref.repo, ["number": ref.number, "login": login])
        guard let pullRequest = payload?.repository?.pullRequest?.id, let user = payload?.user?.id else {
            throw GitHubError.graphQL("no id for \(login)")
        }
        return (pullRequest, user)
    }
}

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

private struct AllUsersPayload: Decodable {
    struct Viewer: Decodable { var login: String }
    struct PageInfo: Decodable {
        var hasNextPage: Bool
        var endCursor: String?
    }
    struct Users: Decodable {
        var nodes: [UsersPayload.User]
        var pageInfo: PageInfo
    }
    struct Repository: Decodable { var assignableUsers: Users }
    var viewer: Viewer?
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
