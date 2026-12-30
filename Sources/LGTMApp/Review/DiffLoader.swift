import Foundation

enum DiffMode: String, Codable, Sendable {
    case full, sinceLastReview
}

/// A unified diff plus the commits it spans.
struct LoadedDiff: Hashable, Sendable {
    var patch: String
    var mode: DiffMode
    var tip: String?                // branch tip the diff ends at; becomes reviewedHead on send
    var from: String?               // merge-base, or reviewedHead in since-last-review mode
    var canShowSinceLastReview: Bool
    var source: String              // short description of where the diff came from
    var generated: [String: Bool] = [:]   // linguist-generated, where the repo's .gitattributes sets or unsets it
    var cut: [OversizedFiles.CutFile] = []  // files whose hunks `patch` only starts
}

enum DiffLoader {
    private static let diffFlags = ["--no-color", "--no-ext-diff", "-M", "--src-prefix=a/", "--dst-prefix=b/"]

    static func load(_ context: ReviewContext, mode: DiffMode) async throws -> LoadedDiff {
        if let pullRequest = context.pullRequest {
            guard let clone = context.repoPath else { return try await loadWithGitHub(pullRequest) }
            let tip = try await fetchPullRequest(pullRequest, in: clone)
            return try await diff(in: clone, base: context.baseRef, tip: tip, reviewedHead: context.reviewedHead, mode: mode)
        }
        guard let directory = context.workingDirectory else { throw ReviewError.missingTrial(context.branch) }
        let tip = try await revParse(context.branch, in: directory)
        return try await diff(in: directory, base: context.baseRef, tip: tip, reviewedHead: context.reviewedHead, mode: mode)
    }

    /// The diff of a commit already loaded, in either mode, without fetching again. Nil when `mode` has nothing of its own to show.
    static func load(_ context: ReviewContext, mode: DiffMode, at tip: String) async throws -> LoadedDiff? {
        guard let directory = directory(of: context) else { return nil }
        if mode == .sinceLastReview {
            guard let reviewedHead = context.reviewedHead, reviewedHead != tip, await commitExists(reviewedHead, in: directory)
            else { return nil }
        }
        let loaded = try await diff(in: directory, base: context.baseRef, tip: tip, reviewedHead: context.reviewedHead, mode: mode)
        return loaded.mode == mode ? loaded : nil
    }

    /// Where the review's commits are; nil for a PR with no local clone.
    private static func directory(of context: ReviewContext) -> String? {
        context.pullRequest == nil ? context.workingDirectory : context.repoPath
    }

    private static func diff(
        in directory: String, base: String, tip: String, reviewedHead: String?, mode: DiffMode
    ) async throws -> LoadedDiff {
        let mergeBase = try await Shell.run(["git", "merge-base", base, tip], in: directory)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var canShowSince = false
        if let reviewedHead, reviewedHead != tip {
            canShowSince = await commitExists(reviewedHead, in: directory)
        }
        var from = mergeBase
        if mode == .sinceLastReview, canShowSince, let reviewedHead { from = reviewedHead }
        let patch = try await Shell.run(["git", "diff"] + diffFlags + ["\(from)..\(tip)"], in: directory)
        let description = from == mergeBase ? "\(base)…\(short(tip))" : "\(short(from))..\(short(tip)) since last review"
        return LoadedDiff(
            patch: patch, mode: from == mergeBase ? .full : .sinceLastReview, tip: tip, from: from,
            canShowSinceLastReview: canShowSince, source: description,
            generated: await generatedAttributes(in: directory, from: from, tip: tip))
    }

    /// The changed paths' linguist-generated, read from `.gitattributes` as of `tip` like GitHub does.
    private static func generatedAttributes(in directory: String, from: String, tip: String) async -> [String: Bool] {
        guard let names = try? await Shell.run(["git", "diff", "--name-only", "-z", "-M", "\(from)..\(tip)"], in: directory)
        else { return [:] }
        let paths = names.split(separator: "\0").map(String.init)
        guard !paths.isEmpty, let output = try? await Shell.run(
            ["git", "check-attr", "-z", "--source=\(tip)", "linguist-generated", "--"] + paths, in: directory)
        else { return [:] }
        return generatedValues(checkAttr: output)
    }

    /// `git check-attr -z` prints path, attribute and value, each NUL-terminated; unspecified paths are left out.
    static func generatedValues(checkAttr output: String) -> [String: Bool] {
        let fields = output.split(separator: "\0", omittingEmptySubsequences: false)
        var values: [String: Bool] = [:]
        for start in stride(from: 0, to: fields.count - 2, by: 3) {
            switch fields[start + 2] {
            case "set", "true": values[String(fields[start])] = true
            case "unset", "false": values[String(fields[start])] = false
            default: break
            }
        }
        return values
    }

    /// Fetches the PR head and base into the clone and returns the head commit.
    private static func fetchPullRequest(_ pullRequest: PullRequestInfo, in clone: String) async throws -> String {
        let base = pullRequest.baseRefName
        do {
            try await Shell.run(["git", "fetch", "--no-tags", "origin", base, pullRequest.headRefName], in: clone)
        } catch {
            // Fork heads aren't branches on origin; GitHub still serves them as pull/<n>/head.
            try await Shell.run(["git", "fetch", "--no-tags", "origin", base, "refs/pull/\(pullRequest.number)/head"], in: clone)
        }
        if await commitExists(pullRequest.headRefOid, in: clone) { return pullRequest.headRefOid }
        return try await revParse("origin/\(pullRequest.headRefName)", in: clone)
    }

    private static func loadWithGitHub(_ pullRequest: PullRequestInfo) async throws -> LoadedDiff {
        let patch = try await Shell.run(["gh", "pr", "diff", "\(pullRequest.number)", "-R", pullRequest.repo])
        return LoadedDiff(
            patch: patch, mode: .full, tip: pullRequest.headRefOid, from: nil, canShowSinceLastReview: false,
            source: "gh pr diff (no local clone of \(pullRequest.repo) in ~/Dev)")
    }

    /// A file as of `tip`, for the page to show the lines between hunks.
    static func source(of path: String, at tip: String, in context: ReviewContext) async throws -> String {
        if let directory = directory(of: context) {
            return try await Shell.run(["git", "show", "\(tip):\(path)"], in: directory)
        }
        guard let pullRequest = context.pullRequest else { throw ReviewError.missingTrial(context.branch) }
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return try await Shell.run([
            "gh", "api", "-H", "Accept: application/vnd.github.raw", "repos/\(pullRequest.repo)/contents/\(encoded)?ref=\(tip)",
        ])
    }

    /// Where the branch is now: the local branch for a trial, GitHub's head for a PR (Claude pushes PR fixes).
    static func currentTip(of context: ReviewContext) async -> String? {
        guard let pullRequest = context.pullRequest else {
            guard let directory = context.workingDirectory else { return nil }
            return try? await revParse("refs/heads/\(context.branch)", in: directory)
        }
        return await pullRequestTip(
            repo: pullRequest.repo, number: pullRequest.number, headRef: pullRequest.headRefName, clone: context.repoPath)
    }

    /// GitHub's head for a PR: `git ls-remote` in the local clone, else `gh pr view`.
    static func pullRequestTip(repo: String, number: Int, headRef: String, clone: String?) async -> String? {
        if let clone {
            let heads = "refs/heads/\(headRef)", pull = "refs/pull/\(number)/head"
            let output = (try? await Shell.run(["git", "ls-remote", "origin", heads, pull], in: clone)) ?? ""
            var refs: [String: String] = [:]
            for line in output.split(whereSeparator: \.isNewline) {
                let fields = line.split(separator: "\t")
                if fields.count == 2 { refs[String(fields[1])] = String(fields[0]) }
            }
            if let tip = refs[pull] ?? refs[heads] { return tip }
        }
        let output = try? await Shell.run(["gh", "pr", "view", "\(number)", "-R", repo, "--json", "headRefOid", "-q", ".headRefOid"])
        return output?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    static func revParse(_ ref: String, in directory: String) async throws -> String {
        try await Shell.run(["git", "rev-parse", "--verify", "\(ref)^{commit}"], in: directory)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func commitExists(_ sha: String, in directory: String) async -> Bool {
        (try? await Shell.run(["git", "cat-file", "-e", "\(sha)^{commit}"], in: directory)) != nil
    }

    static func short(_ sha: String) -> String {
        String(sha.prefix(8))
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
