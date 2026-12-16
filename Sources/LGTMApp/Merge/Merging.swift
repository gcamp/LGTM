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

    var display: String { Shell.displayLine(arguments) }
}

/// GitHub's atomic stack merge, which `gh pr merge` lacks: merges the open PRs below `number` and it into the stack's
/// base, all or none. GitHub routes it through the base's merge queue when there is one.
struct StackMergeRequest: Hashable, Sendable {
    var repo: String
    var number: Int
    var method: MergeMethod

    static let pollInterval = Duration.seconds(2)
    static let maxPolls = 150

    var arguments: [String] {
        ["gh", "api", "--method", "PUT", "repos/\(repo)/pulls/\(number)/merge-async",
         "-f", "merge_method=\(method.rawValue)", "-f", "merge_action=default"]
    }

    func pollArguments(uuid: String) -> [String] {
        ["gh", "api", "repos/\(repo)/pulls/\(number)/merge-async/\(uuid)"]
    }

    /// Submits the merge and polls it until GitHub merges, queues or fails it, or stops polling while it still runs.
    func run() async throws -> StackMergeResult {
        var result = try await Self.result(of: arguments)
        var polls = 0
        while result.status == .pending, let uuid = result.details?.uuid, polls < Self.maxPolls {
            try await Task.sleep(for: Self.pollInterval)
            result = try await Self.result(of: pollArguments(uuid: uuid))
            polls += 1
        }
        return result
    }

    /// GitHub's own message for a refused merge, from the body `gh` prints on stdout.
    private static func result(of arguments: [String]) async throws -> StackMergeResult {
        do {
            return try StackMergeResult.decode(Data(try await Shell.run(arguments).utf8))
        } catch let failure as Shell.Failure {
            if let message = try? StackMergeResult.decode(Data(failure.stdout.utf8)).details?.message, !message.isEmpty {
                throw StackMergeError.refused(message)
            }
            if failure.message.contains("HTTP 404") { throw StackMergeError.unavailable }
            if failure.message.contains("HTTP 409") { throw StackMergeError.alreadyRunning }
            throw failure
        }
    }
}

/// The merge-async endpoints' answer: `details` carries the uuid while pending, the commit once merged, a message on failure.
struct StackMergeResult: Decodable, Hashable, Sendable {
    enum Status: String, Decodable, Sendable { case pending, merged, enqueued, failed }
    struct Details: Decodable, Hashable, Sendable {
        var message: String?
        var uuid: String?
    }

    var status: Status
    var details: Details?

    static func decode(_ data: Data) throws -> StackMergeResult {
        try JSONDecoder().decode(StackMergeResult.self, from: data)
    }
}

enum StackMergeError: Error, CustomStringConvertible {
    case unavailable, alreadyRunning
    case refused(String)

    var description: String {
        switch self {
        case .unavailable: "GitHub's stack merge isn't available for this repo."
        case .alreadyRunning: "GitHub is already merging this stack."
        case .refused(let message): message
        }
    }
}

/// A worktree a quick action created for the PR's branch, which can go once the PR merges.
struct LocalCleanup: Hashable, Sendable {
    var clone: String
    var worktree: String
    var branch: String

    var worktreeName: String { URL(fileURLWithPath: worktree).lastPathComponent }

    var commands: [[String]] {
        Worktrees.removeCommands(worktree: worktree, branch: branch)
    }

    /// Only LGTM's own `<clone>/.claude/worktrees/lgtm-*` worktrees for the PR: on its branch, or on the
    /// `lgtm/<branch>[-n]` branch a quick action made to track it. Never the main checkout or another worktree.
    static func candidates(
        branch: String, clone: String, worktrees: [WorktreeEntry], upstreams: [String: String]
    ) -> [LocalCleanup] {
        let prefix = "\(clone)/.claude/worktrees/\(WorktreePlanner.ownWorktreePrefix)"
        return worktrees.compactMap { entry in
            guard entry.path.hasPrefix(prefix), let local = entry.branch,
                  local == branch || WorktreePlanner.isOwnBranch(local, for: branch, upstream: upstreams[local])
            else { return nil }
            return LocalCleanup(clone: clone, worktree: entry.path, branch: local)
        }
    }

    /// The candidates for `repo`'s `branch` whose worktree is clean and holds nothing the PR lacks.
    @concurrent static func find(repo: String, branch: String, headOid: String) async -> [LocalCleanup] {
        guard let found = RepoLocator.clone(of: repo) else { return [] }
        let clone = FilePaths.canonical(found)
        guard let (worktrees, upstreams) = try? await Worktrees.read(clone: clone) else { return [] }
        var safe: [LocalCleanup] = []
        for cleanup in candidates(branch: branch, clone: clone, worktrees: worktrees, upstreams: upstreams)
        where await cleanup.isSafe(headOid: headOid) {
            safe.append(cleanup)
        }
        return safe
    }

    /// Clean, untracked files included, and at the PR's head (so fully pushed), so removing it loses nothing.
    func isSafe(headOid: String) async -> Bool {
        guard await Worktrees.isClean(worktree, untracked: true),
              let head = try? await Shell.run(["git", "rev-parse", "HEAD"], in: worktree) else { return false }
        return head.trimmingCharacters(in: .whitespacesAndNewlines) == headOid
    }

    /// Checks again right before, since a session may have written there since the sheet opened.
    func remove(headOid: String) async throws {
        guard await isSafe(headOid: headOid) else { throw MergeError.worktreeChanged(worktree) }
        try await Worktrees.remove(worktree: worktree, branch: branch, in: clone)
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
