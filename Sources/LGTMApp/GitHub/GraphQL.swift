import Foundation

/// Queries through `gh api graphql`.
enum GraphQL {
    /// A query's variables in order; a literal reads like a dictionary.
    struct Variables: ExpressibleByDictionaryLiteral, Sendable {
        var pairs: [(key: String, value: any Sendable)]

        init(_ pairs: [(key: String, value: any Sendable)]) {
            self.pairs = pairs
        }

        init(dictionaryLiteral elements: (String, any Sendable)...) {
            pairs = elements.map { (key: $0.0, value: $0.1) }
        }
    }

    /// Strings go with -f, so none is read as a number or an @file; ints with -F, so gh sends them as numbers; string
    /// arrays as repeated `key[]=` fields.
    static func arguments(_ query: String, _ variables: Variables = [:]) -> [String] {
        var args = ["gh", "api", "graphql", "-f", "query=\(query)"]
        for (key, value) in variables.pairs {
            if let values = value as? [String] {
                args += values.flatMap { ["-f", "\(key)[]=\($0)"] }
            } else {
                args += [value is Int ? "-F" : "-f", "\(key)=\(value)"]
            }
        }
        return args
    }

    @concurrent static func run(_ query: String, _ variables: Variables = [:]) async throws -> Data {
        Data(try await Shell.run(arguments(query, variables)).utf8)
    }

    /// A query on one repository, taking `$owner` and `$name` before `variables`; a repo not named "owner/name" throws.
    @concurrent static func run(_ query: String, repo: String, _ variables: Variables = [:]) async throws -> Data {
        guard let (owner, name) = GitHubRepo.split(repo) else { throw GitHubError.graphQL("bad repo \(repo)") }
        return try await run(query, Variables([("owner", owner), ("name", name)] + variables.pairs))
    }

    /// A query on one pull request, taking `$owner`, `$name` and `$number`.
    @concurrent static func pullRequest(_ query: String, repo: String, number: Int) async throws -> Data {
        try await run(query, repo: repo, ["number": number])
    }

    /// Keeps what gh printed when it exits non-zero: one field failing (a repo the token can't see) fails the call.
    @concurrent static func runKeepingPartialData(_ query: String, _ variables: Variables = [:]) async throws -> Data {
        Data(try await Shell.runKeepingOutput(arguments(query, variables)).utf8)
    }

    /// The payload, with ISO-8601 dates; GitHub's first error is thrown.
    static func decode<Payload: Decodable>(_ type: Payload.Type, from data: Data) throws -> Payload? {
        try GraphQLResponse<Payload>.decode(data).payload()
    }

    /// Whatever data came back, ignoring GitHub's errors; throws only when it doesn't decode.
    static func partialData<Payload: Decodable>(_ type: Payload.Type, from data: Data) throws -> Payload? {
        try GraphQLResponse<Payload>.decode(data).data
    }

    @concurrent static func query<Payload: Decodable>(
        _ type: Payload.Type, _ query: String, _ variables: Variables = [:]
    ) async throws -> Payload? {
        try decode(type, from: await run(query, variables))
    }

    @concurrent static func query<Payload: Decodable>(
        _ type: Payload.Type, _ query: String, repo: String, _ variables: Variables = [:]
    ) async throws -> Payload? {
        try decode(type, from: await run(query, repo: repo, variables))
    }
}

/// GitHub's `{data, errors}` envelope around a query's payload.
struct GraphQLResponse<Payload: Decodable>: Decodable {
    struct Message: Decodable { var message: String }
    var data: Payload?
    var errors: [Message]?

    static func decode(_ data: Data) throws -> Self {
        try StateCoding.decoder().decode(Self.self, from: data)
    }

    /// The payload, or GitHub's first error thrown.
    func payload() throws -> Payload? {
        if let message = errors?.first?.message { throw GitHubError.graphQL(message) }
        return data
    }
}

/// A GraphQL connection's `nodes`.
struct Connection<Element: Decodable>: Decodable { var nodes: [Element] }
