import Foundation

/// Turns an unpushed branch into one commit of the same code, so what its commit messages said never leaves the Mac.
enum BranchSquash {
    static func tip(of branch: String, in repoPath: String) async throws -> String {
        try await git(["rev-parse", "--verify", "refs/heads/\(branch)"], in: repoPath)
    }

    /// Moves `branch` from `tip` to a single commit on the point it left `baseRef`, and returns that commit. The old commits
    /// stay under `refs/lgtm/squashed/`. Checkouts on the branch stay clean, since no file changes.
    /// Nil leaves the branch alone: it was pushed, or another branch is built on it.
    static func squash(_ branch: String, from tip: String, onto baseRef: String, message: String, in repoPath: String) async throws -> String? {
        guard try await isPrivate(branch, tip: tip, in: repoPath) else { return nil }
        let base = try await git(["merge-base", baseRef, tip], in: repoPath)
        let signs = (try? await git(["config", "--type=bool", "commit.gpgsign"], in: repoPath)) == "true"
        let commit = try await git(
            ["commit-tree", "\(tip)^{tree}", "-p", base, "-F", "-"] + (signs ? ["-S"] : []), in: repoPath, stdin: message + "\n")
        try await git(["diff", "--quiet", "--no-ext-diff", tip, commit], in: repoPath)
        try await git(["update-ref", "refs/lgtm/squashed/\(WorktreePlanner.slug(branch))-\(tip.prefix(10))", tip], in: repoPath)
        // Naming the old tip makes git refuse if the branch moved meanwhile.
        try await git(["update-ref", "-m", "lgtm: squash to publish", "refs/heads/\(branch)", commit, tip], in: repoPath)
        return commit
    }

    private static func isPrivate(_ branch: String, tip: String, in repoPath: String) async throws -> Bool {
        let holders = try await git(
            ["for-each-ref", "--contains", tip, "--format=%(refname)", "refs/heads", "refs/remotes"], in: repoPath)
        guard holders.split(separator: "\n").allSatisfy({ $0 == "refs/heads/\(branch)" }) else { return false }
        return try await git(["ls-remote", "--heads", "origin", "refs/heads/\(branch)"], in: repoPath).isEmpty
    }

    @discardableResult
    private static func git(_ arguments: [String], in repoPath: String, stdin: String? = nil) async throws -> String {
        try await Shell.run(["git"] + arguments, in: repoPath, stdin: stdin).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
