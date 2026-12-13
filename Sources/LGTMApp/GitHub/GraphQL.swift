import Foundation

/// Queries through `gh api graphql`.
enum GraphQL {
    /// Strings go with -f, so none is read as a number or an @file; ints with -F, so gh sends them as numbers; string
    /// arrays as repeated `key[]=` fields.
    static func arguments(_ query: String, _ variables: KeyValuePairs<String, any Sendable> = [:]) -> [String] {
        var args = ["gh", "api", "graphql", "-f", "query=\(query)"]
        for (key, value) in variables {
            if let values = value as? [String] {
                args += values.flatMap { ["-f", "\(key)[]=\($0)"] }
            } else {
                args += [value is Int ? "-F" : "-f", "\(key)=\(value)"]
            }
        }
        return args
    }

    @concurrent static func run(_ query: String, _ variables: KeyValuePairs<String, any Sendable> = [:]) async throws -> Data {
        Data(try await Shell.run(arguments(query, variables)).utf8)
    }

    /// A query on one pull request, taking `$owner`, `$name` and `$number`.
    @concurrent static func pullRequest(_ query: String, repo: String, number: Int) async throws -> Data {
        guard let (owner, name) = GitHubRepo.split(repo) else { throw GitHubError.graphQL("bad repo \(repo)") }
        return try await run(query, ["owner": owner, "name": name, "number": number])
    }
}

/// GitHub's `{data, errors}` envelope around a query's payload.
struct GraphQLResponse<Payload: Decodable>: Decodable {
    struct Message: Decodable { var message: String }
    var data: Payload?
    var errors: [Message]?

    static func decode(_ data: Data, with decoder: JSONDecoder = JSONDecoder()) throws -> Self {
        try decoder.decode(Self.self, from: data)
    }

    /// The payload, or GitHub's first error thrown.
    func payload() throws -> Payload? {
        if let message = errors?.first?.message { throw GitHubError.graphQL(message) }
        return data
    }
}

/// A GraphQL connection's `nodes`.
struct Connection<Element: Decodable>: Decodable { var nodes: [Element] }
