import Foundation

/// Publish and Discard for trials and GitHub drafts. Never force-pushes.
enum Publishing {
    struct DiscardOptions: Hashable, Sendable {
        var removeWorktree = false
        var deleteBranch = false
        var closePullRequest = false

        /// What Discard does to a trial unless told otherwise: its branch goes, and its worktree if it has its own.
        static func deletingBranch(of trial: LocalTrial) -> DiscardOptions {
            DiscardOptions(removeWorktree: hasSeparateWorktree(trial), deleteBranch: true)
        }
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
        PullRequestState.forgetDraft(repo: pullRequest.repo, number: pullRequest.number)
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
        let repo = trial.draftRepo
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
            try await pushMissingBase(baseBranch(trial.baseRef), in: trial.repoPath) {
                try await hadPullRequest(baseBranch(trial.baseRef), repo: repo, in: trial.repoPath)
            }
            let create = ["gh", "pr", "create", "--head", trial.branch, "--base", context.baseBranch, "--title", trial.title, "--body-file", "-"]
            do {
                let output = try await Shell.run(
                    create + ReviewerCommands.createFlags(reviewers) + GitHubRepo.flag(repo), in: trial.repoPath, stdin: trial.body)
                url = output.split(whereSeparator: \.isNewline).last.flatMap { URL(string: String($0)) }
            } catch where !reviewers.isEmpty {
                // gh opens the PR before requesting reviewers, so a failed request can leave it open.
                guard let opened = try? await pullRequestURL(trial.branch, repo: repo, in: trial.repoPath) else { throw error }
                url = opened
                failure = error.userMessage
            }
        }
        if let ref = url.flatMap({ PullRequestRef.parse($0.absoluteString) }) {
            ProjectStore.recordPublished(trial, pullRequest: ref.key)
            // Before the trial is deleted, or snoozes waiting on it would read it as discarded and wake.
            _ = try? SnoozeRecords.trialPublished(trial.id, as: ref)
            handOver(trial, to: ref)
        }
        try TrialStore.delete(trial.id)
        ReviewDraft.delete(for: context.target)
        if let failure { throw PublishingError.reviewersNotRequested(reviewers, url: url, failure) }
        return url
    }

    /// The PR keeps the trial's notes and the session and T3 thread that wrote it, which its reviews go back to.
    static func handOver(_ trial: LocalTrial, to ref: PullRequestRef, in db: Database = .shared) {
        let record = (try? TrialRecords.record(trial.id, in: db)) ?? trial
        var state = PullRequestState.load(repo: ref.repo, number: ref.number, in: db)
        state.notes = record.notes ?? state.notes
        if record.sessionId != nil || record.threadId != nil {
            state.sessionId = record.sessionId
            state.threadId = record.threadId
        }
        guard state != PullRequestState() else { return }
        try? state.save(repo: ref.repo, number: ref.number, in: db)
    }

    /// Puts Claude's cleanup in place of what the review says, squashing a branch whose commit messages can't go out.
    /// Returns what it couldn't clean. Refuses when the trial changed since Claude read it.
    static func apply(_ cleanup: PublishCleanup, to trial: LocalTrial) async throws -> [String] {
        let read = cleanup.material
        guard var now = TrialStore.record(trial.id), now.title == read.title, now.body == read.body, let tip = read.tip,
              try await BranchSquash.tip(of: now.branch, in: now.repoPath) == tip
        else { throw PublishCleanupError.changed }
        var warnings: [String] = []
        if let message = cleanup.squashMessage {
            let isBase = TrialStore.loadRecords().contains { $0.repoPath == now.repoPath && baseBranch($0.baseRef) == now.branch }
            let squashed = isBase ? nil : try await BranchSquash.squash(
                now.branch, from: tip, onto: now.baseRef, message: message, in: now.repoPath)
            if squashed == nil { warnings += [cleanup.commitWarning].compactMap(\.self) }
            if let squashed, now.reviewedHead == tip { now.reviewedHead = squashed }
        }
        now.title = cleanup.title
        now.body = cleanup.body
        try TrialStore.save(now)
        return warnings
    }

    /// GitHub refuses a PR into a branch it doesn't have, such as an unpublished trial's. Pushing it shows nothing the
    /// stacked branch doesn't. One that had a PR was deleted once merged, so it stays gone and GitHub's refusal shows.
    static func pushMissingBase(_ base: String, in directory: String, hadPullRequest: @Sendable () async throws -> Bool) async throws {
        guard try await Shell.run(["git", "ls-remote", "--heads", "origin", "refs/heads/\(base)"], in: directory).isEmpty,
              (try? await Shell.run(["git", "rev-parse", "--verify", "--quiet", "refs/heads/\(base)"], in: directory)) != nil,
              try await !hadPullRequest()
        else { return }
        try await Shell.run(["git", "push", "origin", "refs/heads/\(base):refs/heads/\(base)"], in: directory)
    }

    private static func hadPullRequest(_ branch: String, repo: String?, in directory: String) async throws -> Bool {
        let list = ["gh", "pr", "list", "--head", branch, "--state", "all", "--json", "number", "-q", ".[].number"]
        return try await !Shell.run(list + GitHubRepo.flag(repo), in: directory)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
            return error.userMessage
        }
    }

    private static func discardTrial(_ trial: LocalTrial, options: DiscardOptions) async throws {
        let worktree = options.removeWorktree && hasSeparateWorktree(trial) ? trial.worktreePath : nil
        if options.deleteBranch && !hasSeparateWorktree(trial) { try await leaveBranch(trial) }
        try await Worktrees.remove(worktree: worktree, branch: options.deleteBranch ? trial.branch : nil, in: trial.repoPath)
        try TrialStore.delete(trial.id)
    }

    /// git won't delete a checked-out branch, so a checkout still on the trial's branch switches to its base first.
    private static func leaveBranch(_ trial: LocalTrial) async throws {
        let path = trial.worktreePath
        guard FileManager.default.fileExists(atPath: path),
              let head = try? await Shell.run(["git", "rev-parse", "--abbrev-ref", "HEAD"], in: path),
              head.trimmingCharacters(in: .whitespacesAndNewlines) == trial.branch else { return }
        guard await Worktrees.isClean(path, untracked: false) else { throw PublishingError.checkoutDirty(path, trial.branch) }
        try await Shell.run(["git", "switch", baseBranch(trial.baseRef)], in: path)
    }

    /// "main" for "origin/main".
    static func baseBranch(_ baseRef: String) -> String {
        baseRef.hasPrefix("origin/") ? String(baseRef.dropFirst("origin/".count)) : baseRef
    }

    private static func edit(number: Int, repo: String?, title: String, body: String, in directory: String?) async throws {
        try await Shell.run(
            ["gh", "pr", "edit", "\(number)", "--title", title, "--body-file", "-"] + GitHubRepo.flag(repo), in: directory, stdin: body)
    }
}

/// Shown through `String(describing:)`, like the other publish errors.
enum PublishingError: Error, CustomStringConvertible {
    case reviewersNotRequested([String], url: URL?, String)
    case checkoutDirty(String, String)

    var description: String {
        switch self {
        case .reviewersNotRequested(let logins, let url, let message):
            "Published \(url?.absoluteString ?? "the PR"), but couldn't request \(logins.joined(separator: ", ")): \(message)"
        case .checkoutDirty(let path, let branch):
            "Can't delete \(branch): it's checked out at \(path) with uncommitted changes."
        }
    }
}
