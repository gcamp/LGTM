import Foundation

/// Puts a PR that was just published in its GitHub stack, as `gh stack link` does: over the user's PR it merges into and
/// under those built on it.
enum StackLinking {
    /// An open PR as the walk through a stack sees it.
    struct Layer: Decodable, Hashable, Sendable {
        var number: Int
        var headRefName: String
        var baseRefName: String
        var viewerDidAuthor: Bool
        var isCrossRepository: Bool
        var stack: Stack?

        /// Only the user's own: a stack shows on each of its PRs, and someone else's isn't ours to change.
        var canStack: Bool { viewerDidAuthor && !isCrossRepository }

        static let fields = """
            number headRefName baseRefName viewerDidAuthor isCrossRepository
            stack { number entries(first: 100) { nodes { position pullRequest { number } } } }
            """
    }

    struct Stack: Decodable, Hashable, Sendable {
        struct Entry: Decodable, Hashable, Sendable {
            struct PullRequest: Decodable, Hashable, Sendable { var number: Int }
            var position: Int
            var pullRequest: PullRequest?
        }
        struct Entries: Decodable, Hashable, Sendable { var nodes: [Entry] }
        var number: Int
        var entries: Entries

        /// The PR a new one goes on, as GitHub only adds to a stack's top.
        var top: Int? { entries.nodes.max { $0.position < $1.position }?.pullRequest?.number }
    }

    /// The change to GitHub's stacks, PRs bottom first.
    enum Plan: Hashable, Sendable {
        case none
        case create([Int])
        case add([Int], to: Int)
        case blocked(String)

        /// `below` and `above` are the open PRs `pullRequest` sits between, each bottom first.
        init(_ pullRequest: Layer, below: [Layer], above: [Layer]) {
            guard pullRequest.stack == nil, !(below.isEmpty && above.isEmpty) else {
                self = .none
                return
            }
            if let stacked = above.first(where: { $0.stack != nil }), let stack = stacked.stack {
                self = .blocked("#\(stacked.number) above it is already in stack #\(stack.number), and GitHub only adds to a stack's top. "
                    + "Unstack #\(stack.number) and run `gh stack link` with all its PRs.")
                return
            }
            let numbers = (below + [pullRequest] + above).map(\.number)
            guard let index = below.lastIndex(where: { $0.stack != nil }), let stack = below[index].stack else {
                self = .create(numbers)
                return
            }
            if stack.top == below[index].number {
                self = .add(Array(numbers[(index + 1)...]), to: stack.number)
            } else {
                self = .blocked("stack #\(stack.number) already goes on from #\(below[index].number) with another PR.")
            }
        }

        func arguments(repo: String) -> [String]? {
            switch self {
            case .none, .blocked: nil
            case .create(let numbers): Self.post("repos/\(repo)/stacks", numbers)
            case .add(let numbers, let stack): Self.post("repos/\(repo)/stacks/\(stack)/add", numbers)
            }
        }

        private static func post(_ path: String, _ numbers: [Int]) -> [String] {
            ["gh", "api", "--method", "POST", path] + numbers.flatMap { ["-F", "pull_requests[]=\($0)"] }
        }
    }

    /// Links the open PR `ref`, whose head is `branch`. Returns why it couldn't: the PR is out either way.
    @concurrent static func link(_ ref: PullRequestRef, branch: String) async -> String? {
        do {
            let plan = try await plan(ref, branch: branch)
            if case .blocked(let reason) = plan { return warning(ref, reason) }
            guard let arguments = plan.arguments(repo: ref.repo) else { return nil }
            try await Shell.run(arguments)
            return nil
        } catch let failure as Shell.Failure {
            return warning(ref, refusal(failure))
        } catch {
            return warning(ref, error.userMessage)
        }
    }

    private static func warning(_ ref: PullRequestRef, _ reason: String) -> String {
        "Published #\(ref.number), but couldn't add it to its stack on GitHub: \(reason)"
    }

    /// GitHub's own message, from the body `gh` prints on stdout.
    static func refusal(_ failure: Shell.Failure) -> String {
        struct Body: Decodable { var message: String }
        if failure.message.contains("HTTP 404") { return "stacks aren't available for this repo." }
        return (try? JSONDecoder().decode(Body.self, from: Data(failure.stdout.utf8)))?.message ?? failure.message
    }

    // MARK: - Reading

    private struct Payload: Decodable {
        struct Repository: Decodable {
            struct Ref: Decodable { var name: String }
            var defaultBranchRef: Ref?
            var pullRequest: Layer?
            var pullRequests: Connection<Layer>?
        }
        var repository: Repository?
    }

    private static func plan(_ ref: PullRequestRef, branch: String) async throws -> Plan {
        let query = """
            query($owner: String!, $name: String!, $number: Int!, $branch: String!) { repository(owner: $owner, name: $name) {
              defaultBranchRef { name } pullRequest(number: $number) { \(Layer.fields) }
              pullRequests(baseRefName: $branch, states: OPEN, first: 20) { nodes { \(Layer.fields) } } } }
            """
        let found = try await GraphQL.query(Payload.self, query, repo: ref.repo, ["number": ref.number, "branch": branch])?.repository
        guard let found, let pullRequest = found.pullRequest else { throw GitHubError.graphQL("no PR \(ref.label)") }
        guard pullRequest.stack == nil, !pullRequest.isCrossRepository else { return .none }
        var seen: Set<Int> = [pullRequest.number]
        var below: [Layer] = []
        var base = pullRequest.baseRefName
        // A release PR's head is the default branch, and what merges into that isn't stacked on it.
        while below.first?.stack == nil, base != found.defaultBranchRef?.name,
              let lower = try await layers(head: base, repo: ref.repo).first(where: \.canStack), seen.insert(lower.number).inserted {
            below.insert(lower, at: 0)
            base = lower.baseRefName
        }
        var above: [Layer] = []
        var candidates = found.pullRequests?.nodes.filter(\.canStack) ?? []
        // Of several on one branch, none is the stack's next: GitHub's stacks don't fork.
        while candidates.count == 1, seen.insert(candidates[0].number).inserted {
            above.append(candidates[0])
            if candidates[0].stack != nil { break }
            candidates = try await layers(base: candidates[0].headRefName, repo: ref.repo).filter(\.canStack)
        }
        return Plan(pullRequest, below: below, above: above)
    }

    private static func layers(head: String, repo: String) async throws -> [Layer] {
        try await layers("headRefName", head, repo: repo)
    }

    private static func layers(base: String, repo: String) async throws -> [Layer] {
        try await layers("baseRefName", base, repo: repo)
    }

    private static func layers(_ argument: String, _ branch: String, repo: String) async throws -> [Layer] {
        let query = """
            query($owner: String!, $name: String!, $branch: String!) { repository(owner: $owner, name: $name) {
              pullRequests(\(argument): $branch, states: OPEN, first: 20) { nodes { \(Layer.fields) } } } }
            """
        return try await GraphQL.query(Payload.self, query, repo: repo, ["branch": branch])?.repository?.pullRequests?.nodes ?? []
    }
}
