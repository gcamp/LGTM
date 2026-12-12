import Foundation

/// Publish and Discard for trials and GitHub drafts. Never force-pushes.
enum Publishing {
    struct DiscardOptions: Hashable, Sendable {
        var removeWorktree = false
        var deleteBranch = false
        var closePullRequest = false
    }

    /// Pushes a trial and opens a ready PR, or marks a draft ready; returns the PR URL.
    static func publish(_ context: ReviewContext) async throws -> URL? {
        if let trial = context.trial { return try await publishTrial(trial, context: context) }
        guard let pullRequest = context.pullRequest else { return nil }
        let state = PullRequestState.load(repo: pullRequest.repo, number: pullRequest.number)
        if state.title != nil || state.body != nil {
            try await edit(number: pullRequest.number, repo: pullRequest.repo, title: context.title, body: context.body, in: nil)
        }
        try await Shell.run(["gh", "pr", "ready", "\(pullRequest.number)", "-R", pullRequest.repo])
        ReviewDraft.delete(for: context.target)
        PullRequestState.delete(repo: pullRequest.repo, number: pullRequest.number)
        return pullRequest.url
    }

    static func discard(_ context: ReviewContext, options: DiscardOptions) async throws {
        if let trial = context.trial {
            try await discardTrial(trial, options: options)
        } else if let pullRequest = context.pullRequest {
            if options.closePullRequest {
                try await Shell.run(["gh", "pr", "close", "\(pullRequest.number)", "-R", pullRequest.repo])
            }
            PullRequestState.delete(repo: pullRequest.repo, number: pullRequest.number)
        }
        ReviewDraft.delete(for: context.target)
    }

    /// Whether Discard can offer to remove the trial's worktree (it isn't the main checkout).
    static func hasSeparateWorktree(_ trial: LocalTrial) -> Bool {
        let worktree = URL(fileURLWithPath: trial.worktreePath).standardizedFileURL
        let checkout = URL(fileURLWithPath: trial.repoPath).standardizedFileURL
        return worktree != checkout && FileManager.default.fileExists(atPath: worktree.path)
    }

    private static func publishTrial(_ trial: LocalTrial, context: ReviewContext) async throws -> URL? {
        let repo = trial.draftPRRepo ?? RepoLocator.originSlug(ofCheckout: trial.repoPath)
        try await Shell.run(["git", "push", "-u", "origin", trial.branch], in: trial.repoPath)
        var url: URL?
        if let number = trial.draftPRNumber {
            try await edit(number: number, repo: repo, title: trial.title, body: trial.body, in: trial.repoPath)
            try await Shell.run(["gh", "pr", "ready", "\(number)"] + repoFlag(repo), in: trial.repoPath)
            let view = try await Shell.run(["gh", "pr", "view", "\(number)", "--json", "url", "-q", ".url"] + repoFlag(repo), in: trial.repoPath)
            url = URL(string: view.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            let output = try await Shell.run(
                ["gh", "pr", "create", "--head", trial.branch, "--base", context.baseBranch, "--title", trial.title, "--body-file", "-"]
                    + repoFlag(repo),
                in: trial.repoPath, stdin: trial.body)
            url = output.split(whereSeparator: \.isNewline).last.flatMap { URL(string: String($0)) }
        }
        if let key = url.flatMap(pullRequestKey) { ProjectStore.recordPublished(trial, pullRequest: key) }
        try TrialStore.delete(trial.id)
        ReviewDraft.delete(for: context.target)
        return url
    }

    /// "https://github.com/Owner/Name/pull/12" → "owner/name#12".
    static func pullRequestKey(_ url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 4, parts[2] == "pull", let number = Int(parts[3]) else { return nil }
        return "\(parts[0])/\(parts[1])".lowercased() + "#\(number)"
    }

    private static func discardTrial(_ trial: LocalTrial, options: DiscardOptions) async throws {
        if options.removeWorktree, hasSeparateWorktree(trial) {
            try await Shell.run(["git", "worktree", "remove", trial.worktreePath], in: trial.repoPath)
        }
        if options.deleteBranch {
            try await Shell.run(["git", "branch", "-D", trial.branch], in: trial.repoPath)
        }
        try TrialStore.delete(trial.id)
    }

    private static func edit(number: Int, repo: String?, title: String, body: String, in directory: String?) async throws {
        try await Shell.run(
            ["gh", "pr", "edit", "\(number)", "--title", title, "--body-file", "-"] + repoFlag(repo), in: directory, stdin: body)
    }

    private static func repoFlag(_ repo: String?) -> [String] {
        repo.map { ["-R", $0] } ?? []
    }
}
