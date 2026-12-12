import Foundation

/// Fetches what a quick action's prompt quotes from GitHub: failing checks with their logs, or review feedback.
enum QuickActionGathering {
    /// Jobs whose logs are quoted; the rest are listed with their link.
    static let maxLoggedJobs = 4

    @concurrent static func details(for action: QuickAction, subject: QuickActionSubject) async throws -> QuickActionDetails {
        guard let pr = subject.pullRequest else { return .none }
        switch action {
        case .fixCI: return .failingChecks(try await failingChecks(repo: pr.repo, number: pr.number))
        case .addressReviews: return .feedback(try await feedback(repo: pr.repo, number: pr.number))
        case .updateBase, .continueProject, .custom: return .none
        }
    }

    static func failingChecks(repo: String, number: Int) async throws -> [FailingCheck] {
        let output: String
        do {
            output = try await Shell.run(
                ["gh", "pr", "checks", "\(number)", "-R", repo, "--json", "name,state,link,workflow,bucket"])
        } catch let failure as Shell.Failure where !failure.stdout.isEmpty {
            // gh exits non-zero when checks fail or are pending, but still prints them.
            output = failure.stdout
        }
        let checks = try JSONDecoder().decode([CheckEntry].self, from: Data(output.utf8))
        var failing: [FailingCheck] = []
        for check in checks where check.bucket == "fail" || check.bucket == "cancel" {
            var entry = FailingCheck(
                name: check.name, workflow: check.workflow ?? "", state: check.state, link: check.link,
                jobId: check.link.flatMap(jobId(fromCheckLink:)))
            if let jobId = entry.jobId, failing.filter({ $0.log != nil }).count < maxLoggedJobs {
                entry.log = try? await jobLog(jobId, repo: repo)
            }
            failing.append(entry)
        }
        return failing
    }

    /// The job id in a GitHub Actions link, ".../actions/runs/<run>/job/<job>".
    static func jobId(fromCheckLink link: String) -> String? {
        guard let match = link.firstMatch(of: /\/actions\/runs\/\d+\/job\/(\d+)/) else { return nil }
        return String(match.1)
    }

    private static func jobLog(_ jobId: String, repo: String) async throws -> String {
        let log = try await Shell.run(["gh", "run", "view", "--job", jobId, "-R", repo, "--log-failed"])
        return JobLog.condense(log)
    }

    private static let feedbackQuery = """
        query($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) {
            pullRequest(number: $number) {
              reviewThreads(first: 100) {
                nodes {
                  isResolved isOutdated path line
                  comments(first: 20) { nodes { author { login __typename } body url } }
                }
              }
              reviews(last: 30) { nodes { author { login __typename } state body url } }
              comments(last: 30) { nodes { author { login __typename } body url } }
            }
          }
        }
        """

    static func feedback(repo: String, number: Int) async throws -> ReviewFeedback {
        let parts = repo.split(separator: "/").map(String.init)
        guard parts.count == 2 else { throw GitHubError.graphQL("bad repo \(repo)") }
        let output = try await Shell.run([
            "gh", "api", "graphql", "-f", "query=\(feedbackQuery)", "-F", "owner=\(parts[0])", "-F", "name=\(parts[1])",
            "-F", "number=\(number)",
        ])
        return try parseFeedback(Data(output.utf8))
    }

    static func parseFeedback(_ data: Data) throws -> ReviewFeedback {
        let response = try JSONDecoder().decode(FeedbackResponse.self, from: data)
        if let message = response.errors?.first?.message { throw GitHubError.graphQL(message) }
        guard let pr = response.data?.repository?.pullRequest else { throw GitHubError.graphQL("no such pull request") }
        var feedback = ReviewFeedback()
        feedback.threads = pr.reviewThreads.nodes.filter { !$0.isResolved }.map { thread in
            ReviewThread(
                path: thread.path, line: thread.line, isOutdated: thread.isOutdated,
                comments: thread.comments.nodes.map(\.comment))
        }
        feedback.reviews = pr.reviews.nodes.filter { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { ReviewFeedback.Review(state: $0.state, comment: $0.comment) }
        feedback.comments = pr.comments.nodes.map(\.comment)
            .filter { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return feedback
    }

    private struct CheckEntry: Decodable {
        var name: String
        var state: String
        var link: String?
        var workflow: String?
        var bucket: String?
    }
}

/// Shrinks a `gh run view --log-failed` log to what diagnosing needs.
enum JobLog {
    static let tailLines = 300
    static let maxLineLength = 400
    static let maxEarlierErrors = 40

    /// Drops the job/step/timestamp columns, colour codes and post-job cleanup, then keeps the last `tailLines`
    /// lines plus the distinct error-looking lines before them.
    static func condense(_ raw: String) -> String {
        var lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(clean)
        if let cleanup = lines.firstIndex(of: "Post job cleanup.") { lines = Array(lines[..<cleanup]) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        let tailStart = max(0, lines.count - tailLines)
        var earlierErrors: [String] = []
        var seen: Set<String> = []
        for line in lines[..<tailStart] where looksLikeError(line) && seen.insert(line).inserted {
            earlierErrors.append(line)
        }
        var output: [String] = []
        if tailStart > 0 {
            output.append("[\(tailStart) earlier lines omitted]")
            if !earlierErrors.isEmpty {
                output.append("[error-looking lines among them:]")
                output += earlierErrors.prefix(maxEarlierErrors)
                output.append("[last \(lines.count - tailStart) lines:]")
            }
        }
        output += lines[tailStart...]
        return output.joined(separator: "\n")
    }

    static func clean(_ rawLine: Substring) -> String {
        var line = rawLine
        let columns = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
        if columns.count == 3 { line = columns[2] }
        var text = String(line)
        if let stamp = text.prefixMatch(of: /\d{4}-\d\d-\d\dT[\d:.]+Z ?/) { text.removeSubrange(stamp.range) }
        // gh prints the escape character as a literal "^[".
        text = text.replacing(/(?:\x{1B}|\^\[)\[[0-9;]*[A-Za-z]/, with: "")
        if text.hasSuffix("\r") { text.removeLast() }
        return text.count > maxLineLength ? String(text.prefix(maxLineLength)) + "…" : text
    }

    /// Skips "##[group]Run" lines, which echo the step's script rather than its output.
    static func looksLikeError(_ line: String) -> Bool {
        guard !line.hasPrefix("##[group]Run") else { return false }
        return line.contains("##[error]") || line.contains(/\bFAILED\b/) || line.contains("error:") || line.contains("Error:")
            || line.contains("error[")
    }
}

private struct FeedbackResponse: Decodable {
    struct Message: Decodable { var message: String }
    struct Payload: Decodable { var repository: Repository? }
    struct Repository: Decodable { var pullRequest: PullRequest? }
    struct Connection<Node: Decodable>: Decodable { var nodes: [Node] }
    struct Author: Decodable {
        var login: String
        var __typename: String?
    }
    struct Comment: Decodable {
        var author: Author?
        var body: String
        var url: String?

        var comment: FeedbackComment {
            let login = author?.login ?? "ghost"
            let isBot = author?.__typename == "Bot" || login.hasSuffix("[bot]")
            return FeedbackComment(author: login, isBot: isBot, body: body, url: url)
        }
    }
    struct Thread: Decodable {
        var isResolved: Bool
        var isOutdated: Bool
        var path: String
        var line: Int?
        var comments: Connection<Comment>
    }
    struct Review: Decodable {
        var author: Author?
        var state: String
        var body: String
        var url: String?

        var comment: FeedbackComment { Comment(author: author, body: body, url: url).comment }
    }
    struct PullRequest: Decodable {
        var reviewThreads: Connection<Thread>
        var reviews: Connection<Review>
        var comments: Connection<Comment>
    }

    var data: Payload?
    var errors: [Message]?
}
