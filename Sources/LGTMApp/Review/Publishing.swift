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
        let reviewers = state.reviewers ?? []
        let failure = await requestReviewers(reviewers, number: pullRequest.number, repo: pullRequest.repo, in: nil)
        ReviewDraft.delete(for: context.target)
        PullRequestState.delete(repo: pullRequest.repo, number: pullRequest.number)
        if let failure { throw PublishingError.reviewersNotRequested(reviewers, url: pullRequest.url, failure) }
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
        // Picked in the inspector after the context was resolved, so read from the record.
        let reviewers = TrialStore.record(trial.id)?.reviewers ?? trial.reviewers ?? []
        try await Shell.run(["git", "push", "-u", "origin", trial.branch], in: trial.repoPath)
        var url: URL?
        var failure: String?
        if let number = trial.draftPRNumber {
            try await edit(number: number, repo: repo, title: trial.title, body: trial.body, in: trial.repoPath)
            try await Shell.run(["gh", "pr", "ready", "\(number)"] + GitHubRepo.flag(repo), in: trial.repoPath)
            url = try await pullRequestURL(String(number), repo: repo, in: trial.repoPath)
            failure = await requestReviewers(reviewers, number: number, repo: repo, in: trial.repoPath)
        } else {
            let create = ["gh", "pr", "create", "--head", trial.branch, "--base", context.baseBranch, "--title", trial.title, "--body-file", "-"]
            do {
                let output = try await Shell.run(
                    create + ReviewerCommands.createFlags(reviewers) + GitHubRepo.flag(repo), in: trial.repoPath, stdin: trial.body)
                url = output.split(whereSeparator: \.isNewline).last.flatMap { URL(string: String($0)) }
            } catch where !reviewers.isEmpty {
                // gh opens the PR before requesting reviewers, so a failed request can leave it open.
                guard let opened = try? await pullRequestURL(trial.branch, repo: repo, in: trial.repoPath) else { throw error }
                url = opened
                failure = GitHubClient.describe(error)
            }
        }
        if let key = url.flatMap(pullRequestKey) { ProjectStore.recordPublished(trial, pullRequest: key) }
        // Before the trial is deleted, or snoozes waiting on it would read it as discarded and wake.
        if let ref = url.flatMap(pullRequestRef) { try? SnoozeRecords.trialPublished(trial.id, as: PullRequestRef(repo: ref.repo, number: ref.number)) }
        try TrialStore.delete(trial.id)
        ReviewDraft.delete(for: context.target)
        if let failure { throw PublishingError.reviewersNotRequested(reviewers, url: url, failure) }
        return url
    }

    /// The PR for a number or branch.
    private static func pullRequestURL(_ selector: String, repo: String?, in directory: String) async throws -> URL? {
        let view = try await Shell.run(["gh", "pr", "view", selector, "--json", "url", "-q", ".url"] + GitHubRepo.flag(repo), in: directory)
        return URL(string: view.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Runs after `gh pr ready`, so GitHub notifies them; returns why it failed, if it did.
    private static func requestReviewers(_ logins: [String], number: Int, repo: String?, in directory: String?) async -> String? {
        guard !logins.isEmpty else { return nil }
        do {
            try await Shell.run(ReviewerCommands.add(logins, number: number, repo: repo), in: directory)
            return nil
        } catch {
            return GitHubClient.describe(error)
        }
    }

    /// "https://github.com/Owner/Name/pull/12" → "owner/name#12".
    static func pullRequestKey(_ url: URL) -> String? {
        pullRequestRef(url).map { Project.pullRequestKey(repo: $0.repo, number: $0.number) }
    }

    /// "https://github.com/Owner/Name/pull/12" → ("Owner/Name", 12).
    static func pullRequestRef(_ url: URL) -> (repo: String, number: Int)? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 4, parts[2] == "pull", let number = Int(parts[3]) else { return nil }
        return ("\(parts[0])/\(parts[1])", number)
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
            ["gh", "pr", "edit", "\(number)", "--title", title, "--body-file", "-"] + GitHubRepo.flag(repo), in: directory, stdin: body)
    }
}

/// Shown through `String(describing:)`, like the other publish errors.
enum PublishingError: Error, CustomStringConvertible {
    case reviewersNotRequested([String], url: URL?, String)

    var description: String {
        switch self {
        case .reviewersNotRequested(let logins, let url, let message):
            "Published \(url?.absoluteString ?? "the PR"), but couldn't request \(logins.joined(separator: ", ")): \(message)"
        }
    }
}
