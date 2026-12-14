import Foundation

/// GitHub's notifications inbox through `gh api`, with the same token as the PR search.
enum NotificationsClient {
    /// Read threads too, like github.com/notifications; done ones aren't listed.
    static let firstPage = "notifications?all=true&per_page=50"
    /// 200 threads: read ones stay until done, so the tail can grow; 50 is the API's page maximum.
    static let maxPages = 4
    static let enrichmentBatch = 50

    enum Fetch: Sendable {
        case notModified(pollInterval: Double)
        case modified([InboxItem], validators: InboxValidators, pollInterval: Double)
    }

    /// Inbox threads, read and unread, newest first; `validators` from the last fetch make an unchanged inbox a 304.
    static func fetch(since validators: InboxValidators?) async throws -> Fetch {
        let first = try await get(firstPage, validators: validators)
        let interval = InboxPolling.interval(header: first.headers["x-poll-interval"])
        if first.status == 304 { return .notModified(pollInterval: interval) }
        var items: [InboxItem] = []
        var response = first
        var pages = 1
        while true {
            items += try NotificationThread.decodeList(Data(response.body.utf8)).map(\.item)
            guard pages < maxPages, let next = HTTPResponse.nextPagePath(response.headers["link"]) else { break }
            response = try await get(next, validators: nil)
            pages += 1
        }
        return .modified(items.sorted { $0.updatedAt > $1.updatedAt }, validators: InboxValidators(first), pollInterval: interval)
    }

    static func requestArguments(path: String, validators: InboxValidators?) -> [String] {
        ["gh", "api", "-i", path] + (validators?.requestHeaders ?? [])
    }

    private static func get(_ path: String, validators: InboxValidators?) async throws -> HTTPResponse {
        let output: String
        do {
            output = try await Shell.run(requestArguments(path: path, validators: validators))
        } catch let failure as Shell.Failure {
            // gh exits 1 on a 304 but still prints the headers.
            guard let response = HTTPResponse.parse(failure.stdout), response.status == 304 else { throw failure }
            return response
        }
        guard let response = HTTPResponse.parse(output) else { throw GitHubError.graphQL("unreadable notifications response") }
        return response
    }

    // MARK: - Read and done

    static func markReadCommand(_ id: InboxItem.ID) -> [String] {
        ["gh", "api", "--method", "PATCH", "notifications/threads/\(threadPath(id))"]
    }

    static func markDoneCommand(_ id: InboxItem.ID) -> [String] {
        ["gh", "api", "--method", "DELETE", "notifications/threads/\(threadPath(id))"]
    }

    /// GitHub's Unsubscribe: no more notifications until the user comments or is mentioned.
    static func unsubscribeCommand(_ id: InboxItem.ID) -> [String] {
        ["gh", "api", "--method", "DELETE", "notifications/threads/\(threadPath(id))/subscription"]
    }

    static func subscribeCommand(_ id: InboxItem.ID) -> [String] {
        ["gh", "api", "--method", "PUT", "notifications/threads/\(threadPath(id))/subscription", "-F", "ignored=false"]
    }

    /// Thread ids are numeric; anything else must not reach the API path.
    private static func threadPath(_ id: InboxItem.ID) -> String {
        id.allSatisfy(\.isNumber) ? id : "invalid"
    }

    // MARK: - Enrichment

    /// PR and issue state, CI and author for each item, in one aliased GraphQL query per batch of 50.
    static func details(for items: [InboxItem]) async -> [InboxItem.ID: InboxDetails] {
        var result: [InboxItem.ID: InboxDetails] = [:]
        var start = 0
        while start < items.count {
            let batch = Array(items[start..<min(start + enrichmentBatch, items.count)])
            start += enrichmentBatch
            guard let query = enrichmentQuery(for: batch) else { continue }
            let output: String
            do {
                output = try await Shell.run(["gh", "api", "graphql", "-f", "query=\(query)"])
            } catch let failure as Shell.Failure {
                // gh exits 1 when any alias errors (e.g. a repo the token can't see) but prints the partial data.
                output = failure.stdout
            } catch {
                continue
            }
            result.merge(parseDetails(Data(output.utf8), batch: batch)) { _, new in new }
            ReviewThreadCounts.note(parseReviewThreadCounts(Data(output.utf8), batch: batch))
        }
        return result
    }

    /// Alias `n<i>` is `batch[i]`; nil when nothing in the batch is a PR or issue.
    static func enrichmentQuery(for batch: [InboxItem]) -> String? {
        var fields: [String] = []
        for (index, item) in batch.enumerated() {
            guard let number = item.number, let field = subjectField(item.kind, number: number) else { continue }
            let parts = item.repo.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            fields.append("n\(index): repository(owner: \(quoted(parts[0])), name: \(quoted(parts[1]))) { \(field) }")
        }
        return fields.isEmpty ? nil : "query {\n  " + fields.joined(separator: "\n  ") + "\n}"
    }

    private static func subjectField(_ kind: InboxSubjectKind, number: Int) -> String? {
        switch kind {
        case .pullRequest:
            "pullRequest(number: \(number)) { state isDraft author { login } reviewThreads { totalCount } "
                + "commits(last: 1) { nodes { commit { statusCheckRollup { state } } } } }"
        case .issue:
            "issue(number: \(number)) { state author { login } }"
        default:
            nil
        }
    }

    private static func quoted(_ string: String) -> String {
        "\"" + string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Each PR's review thread count, which sizes its conversation query.
    static func parseReviewThreadCounts(_ data: Data, batch: [InboxItem]) -> [PullRequestRef: Int] {
        guard let nodes = try? JSONDecoder().decode(EnrichmentResponse.self, from: data).data else { return [:] }
        var counts: [PullRequestRef: Int] = [:]
        for (index, item) in batch.enumerated() {
            guard let number = item.number, let count = (nodes["n\(index)"] ?? nil)?.pullRequest?.reviewThreads?.totalCount else {
                continue
            }
            counts[PullRequestRef(repo: item.repo, number: number)] = count
        }
        return counts
    }

    static func parseDetails(_ data: Data, batch: [InboxItem]) -> [InboxItem.ID: InboxDetails] {
        guard let response = try? JSONDecoder().decode(EnrichmentResponse.self, from: data), let nodes = response.data else {
            return [:]
        }
        var result: [InboxItem.ID: InboxDetails] = [:]
        for (index, item) in batch.enumerated() {
            guard let node = nodes["n\(index)"] ?? nil else { continue }
            if let pr = node.pullRequest {
                result[item.id] = pr.details
            } else if let issue = node.issue {
                result[item.id] = issue.details
            }
        }
        return result
    }
}

private struct EnrichmentResponse: Decodable {
    struct Author: Decodable { var login: String }
    struct Count: Decodable { var totalCount: Int }
    struct PullRequest: Decodable {
        struct Commits: Decodable {
            struct Entry: Decodable { var commit: Commit }
            struct Commit: Decodable { var statusCheckRollup: Rollup? }
            struct Rollup: Decodable { var state: String }
            var nodes: [Entry]
        }
        var state: String
        var isDraft: Bool
        var author: Author?
        var reviewThreads: Count?
        var commits: Commits?

        var details: InboxDetails {
            let subjectState: InboxSubjectState = switch state {
            case "MERGED": .merged
            case "CLOSED": .closed
            default: isDraft ? .draft : .open
            }
            return InboxDetails(
                state: subjectState, ci: CIState(rollup: commits?.nodes.first?.commit.statusCheckRollup?.state),
                author: author?.login)
        }
    }
    struct Issue: Decodable {
        var state: String
        var author: Author?

        var details: InboxDetails {
            InboxDetails(state: state == "CLOSED" ? .closed : .open, author: author?.login)
        }
    }
    struct Repository: Decodable {
        var pullRequest: PullRequest?
        var issue: Issue?
    }
    var data: [String: Repository?]?
}
