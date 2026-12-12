import Foundation
import LGTMCore

/// Queries through `gh api graphql`.
enum GraphQL {
    /// Strings go with -f, so none is read as a number or an @file; ints with -F, so gh sends them as numbers.
    static func arguments(_ query: String, _ variables: KeyValuePairs<String, any Sendable> = [:]) -> [String] {
        var args = ["gh", "api", "graphql", "-f", "query=\(query)"]
        for (key, value) in variables {
            args += [value is Int ? "-F" : "-f", "\(key)=\(value)"]
        }
        return args
    }

    @concurrent static func run(_ query: String, _ variables: KeyValuePairs<String, any Sendable> = [:]) async throws -> Data {
        Data(try await Shell.run(arguments(query, variables)).utf8)
    }

    /// A query on one pull request, taking `$owner`, `$name` and `$number`.
    @concurrent static func pullRequest(_ query: String, repo: String, number: Int) async throws -> Data {
        guard let (owner, name) = split(repo) else { throw GitHubError.graphQL("bad repo \(repo)") }
        return try await run(query, ["owner": owner, "name": name, "number": number])
    }

    /// "owner/name" as its two parts.
    static func split(_ repo: String) -> (owner: String, name: String)? {
        let parts = repo.split(separator: "/").map(String.init)
        return parts.count == 2 ? (parts[0], parts[1]) : nil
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
