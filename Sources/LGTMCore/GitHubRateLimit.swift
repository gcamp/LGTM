import Foundation

/// GitHub's API budgets as `gh` spends them. A rate-limited answer pauses the budget it came from, and every `gh` call
/// on it fails at once without reaching GitHub until the budget resets.
public actor GitHubRateLimit {
    public static let shared = GitHubRateLimit()

    public enum Resource: String, Sendable, CaseIterable {
        case core, graphql
    }

    /// Thrown in place of running `gh` while its budget is paused.
    public struct Paused: Error, CustomStringConvertible, Sendable {
        public let until: Date

        public var description: String {
            "GitHub's API limit is used up until \(until.formatted(date: .omitted, time: .shortened))."
        }
    }

    enum Limit: Equatable {
        case primary, secondary
    }

    /// GitHub asks for at least a minute after a secondary limit, doubling while it keeps refusing.
    static let firstBackoff: TimeInterval = 60
    static let maxBackoff: TimeInterval = 15 * 60

    private let probe: @Sendable (Resource) async -> String
    private var pausedUntil: [Resource: Date] = [:]
    private var backoff: TimeInterval?

    /// `probe` returns `gh api -i` output for a request on the budget, whose headers say when it resets.
    init(probe: @escaping @Sendable (Resource) async -> String = GitHubRateLimit.probe) {
        self.probe = probe
    }

    /// The budgets a `gh` command spends; none for commands that don't call the API.
    public static func resources(of args: [String]) -> Set<Resource> {
        guard args.first == "gh", args.count > 1 else { return [] }
        switch args[1] {
        case "api": return args.dropFirst(2).contains("graphql") ? [.graphql] : [.core]
        case "pr": return args.count > 2 && args[2] == "diff" ? [.core] : [.graphql]
        case "run", "repo", "issue", "release", "workflow": return [.core]
        default: return []
        }
    }

    /// Throws `Paused` while any of `resources` is.
    public func admit(_ resources: Set<Resource>, now: Date = .now) throws {
        if let until = resources.compactMap({ pausedUntil[$0] }).filter({ $0 > now }).max() { throw Paused(until: until) }
    }

    public func succeeded() {
        backoff = nil
    }

    /// Pauses the budgets `failure` was refused on, if it was a rate limit, and returns the pause to throw in its place.
    public func pause(after failure: Shell.Failure, resources: Set<Resource>, now: Date = .now) async -> Paused? {
        guard let limit = Self.limit(in: failure) else { return nil }
        // Calls that were in flight together all come back refused; the first one decides the pause.
        if (try? admit(resources, now: now)) == nil { return Paused(until: pausedUntil(resources)) }
        let affected = limit == .secondary ? Set(Resource.allCases) : resources
        let fallback = nextBackoff()
        for resource in affected { pausedUntil[resource] = now.addingTimeInterval(fallback) }
        guard limit == .primary else { return Paused(until: pausedUntil(affected)) }
        for resource in affected {
            if let reset = Self.resumeDate(headers: await probe(resource), now: now) { pausedUntil[resource] = reset }
        }
        return Paused(until: pausedUntil(affected))
    }

    private func pausedUntil(_ resources: Set<Resource>) -> Date {
        resources.compactMap { pausedUntil[$0] }.max() ?? .now
    }

    private func nextBackoff() -> TimeInterval {
        let next = min(max(Self.firstBackoff, (backoff ?? 0) * 2), Self.maxBackoff)
        backoff = next
        return next
    }

    static func limit(in failure: Shell.Failure) -> Limit? {
        let text = failure.stderr.lowercased()
        if text.contains("secondary rate limit") || text.contains("abuse detection") || text.contains("http 429") { return .secondary }
        if text.contains("rate limit") && text.contains("exceeded") { return .primary }
        return nil
    }

    /// When a rate-limited budget frees up, from `Retry-After` or an exhausted budget's `X-RateLimit-Reset`.
    static func resumeDate(headers text: String, now: Date) -> Date? {
        var headers: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if let seconds = headers["retry-after"].flatMap(TimeInterval.init), seconds > 0 { return now.addingTimeInterval(seconds) }
        guard headers["x-ratelimit-remaining"] == "0", let reset = headers["x-ratelimit-reset"].flatMap(TimeInterval.init) else {
            return nil
        }
        let date = Date(timeIntervalSince1970: reset)
        return date > now ? date : nil
    }

    /// A refused request costs nothing, and its headers are the budget's own; `rate_limit`'s body can lag for GraphQL.
    @Sendable static func probe(_ resource: Resource) async -> String {
        let args = switch resource {
        case .core: ["gh", "api", "-i", "rate_limit"]
        case .graphql: ["gh", "api", "-i", "graphql", "-f", "query={ rateLimit { remaining } }"]
        }
        do {
            return try await Shell.execute(args)
        } catch let failure as Shell.Failure {
            return failure.stdout
        } catch {
            return ""
        }
    }
}
