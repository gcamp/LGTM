import Foundation

/// A `gh pr merge` the user confirmed. Never `--admin`.
struct MergeRequest: Hashable, Sendable {
    var repo: String
    var number: Int
    var method: MergeMethod
    var deleteBranch = true
    var subject: String?
    var body: String?
    /// Enable auto-merge instead of merging now.
    var auto = false
    /// Refuses the merge if someone pushed after the sheet loaded.
    var headOid: String?

    /// gh skips local branches with `-R`; auto-merge leaves deletion to the repo's setting, so `--delete-branch` is dropped.
    var arguments: [String] {
        var args = ["gh", "pr", "merge", "\(number)", "-R", repo, method.ghFlag]
        if auto { args.append("--auto") } else if deleteBranch { args.append("--delete-branch") }
        if method == .squash {
            if let subject { args += ["--subject", subject] }
            if let body { args += ["--body", body] }
        }
        if let headOid { args += ["--match-head-commit", headOid] }
        return args
    }

    /// The command as a shell line, for dry runs.
    var display: String {
        arguments.map(Self.quoted).joined(separator: " ")
    }

    private static func quoted(_ argument: String) -> String {
        guard argument.isEmpty || argument.contains(where: { " \n'\"#()$`&;|<>*?".contains($0) }) else { return argument }
        return "'\(argument.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

/// A worktree a quick action created for the PR's branch, which can go once the PR merges.
struct LocalCleanup: Hashable, Sendable {
    var clone: String
    var worktree: String
    var branch: String

    var worktreeName: String { URL(fileURLWithPath: worktree).lastPathComponent }

    var commands: [[String]] {
        [["git", "worktree", "remove", worktree], ["git", "branch", "-D", branch]]
    }

    /// Only PRDesk's own `<clone>/.claude/worktrees/prdesk-*` worktrees; never the main checkout or another worktree.
    static func candidate(branch: String, clone: String, worktrees: [WorktreeEntry]) -> LocalCleanup? {
        let prefix = "\(clone)/.claude/worktrees/prdesk-"
        guard let entry = worktrees.first(where: { $0.branch == branch }), entry.path.hasPrefix(prefix) else { return nil }
        return LocalCleanup(clone: clone, worktree: entry.path, branch: branch)
    }

    /// The candidate for `repo`'s `branch` when its worktree is clean and holds nothing the PR lacks.
    @concurrent static func find(repo: String, branch: String, headOid: String) async -> LocalCleanup? {
        guard let found = RepoLocator.clone(of: repo) else { return nil }
        let clone = BackgroundSessions.canonical(found)
        guard let porcelain = try? await Shell.run(["git", "worktree", "list", "--porcelain"], in: clone) else { return nil }
        let worktrees = WorktreePlanner.parse(porcelain: porcelain).map {
            WorktreeEntry(path: BackgroundSessions.canonical($0.path), branch: $0.branch)
        }
        guard let cleanup = candidate(branch: branch, clone: clone, worktrees: worktrees),
              await cleanup.isSafe(headOid: headOid) else { return nil }
        return cleanup
    }

    /// Clean, untracked files included, and at the PR's head, so removing it loses nothing.
    func isSafe(headOid: String) async -> Bool {
        guard let status = try? await Shell.run(["git", "status", "--porcelain"], in: worktree),
              status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let head = try? await Shell.run(["git", "rev-parse", "HEAD"], in: worktree) else { return false }
        return head.trimmingCharacters(in: .whitespacesAndNewlines) == headOid
    }

    /// Checks again right before, since a session may have written there since the sheet opened.
    func remove(headOid: String) async throws {
        guard await isSafe(headOid: headOid) else { throw MergeError.worktreeChanged(worktree) }
        for command in commands { try await Shell.run(command, in: clone) }
    }
}

enum MergeError: Error, CustomStringConvertible {
    case worktreeChanged(String)

    var description: String {
        switch self {
        case .worktreeChanged(let path): "Kept \(path): it has changes or commits the PR lacks."
        }
    }
}
