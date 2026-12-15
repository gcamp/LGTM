import Foundation

/// One entry of `git worktree list --porcelain`.
struct WorktreeEntry: Hashable, Sendable {
    var path: String
    var branch: String?     // short name; nil when detached or bare
    var locked = false
}

/// Where a quick action's session works.
enum WorkingDirectory: Hashable, Sendable {
    /// A checkout already on `branch`.
    case existing(path: String, branch: String)
    /// A new worktree on `branch`; with an `upstream`, the branch is created from origin/<upstream> and tracks it.
    case create(path: String, branch: String, upstream: String?)

    var path: String {
        switch self {
        case .existing(let path, _): path
        case .create(let path, _, _): path
        }
    }

    /// The local branch the session commits on.
    var branch: String {
        switch self {
        case .existing(_, let branch): branch
        case .create(_, let branch, _): branch
        }
    }
}

/// What the planner knows about a clone's checkouts and branches.
struct CloneState: Hashable, Sendable {
    var worktrees: [WorktreeEntry] = []
    /// Worktrees with uncommitted changes.
    var dirty: Set<String> = []
    /// Local branch → its upstream, e.g. "origin/gcamp/fix"; "" when it has none.
    var branches: [String: String] = [:]
    /// Paths already taken on disk.
    var occupied: Set<String> = []
}

/// Picks the checkout a session works in without ever switching the branch of an existing one, or touching one
/// that is dirty, locked or the clone's main checkout.
enum WorktreePlanner {
    static let ownBranchPrefix = "lgtm/"
    static let ownWorktreePrefix = "lgtm-"

    static func parse(porcelain: String) -> [WorktreeEntry] {
        var entries: [WorktreeEntry] = []
        for block in porcelain.components(separatedBy: "\n\n") {
            var entry: WorktreeEntry?
            for line in block.split(separator: "\n") {
                if line.hasPrefix("worktree ") {
                    entry = WorktreeEntry(path: String(line.dropFirst("worktree ".count)))
                } else if line.hasPrefix("branch refs/heads/") {
                    entry?.branch = String(line.dropFirst("branch refs/heads/".count))
                } else if line == "locked" || line.hasPrefix("locked ") || line == "prunable" || line.hasPrefix("prunable ") {
                    entry?.locked = true
                }
            }
            if let entry { entries.append(entry) }
        }
        return entries
    }

    /// `for-each-ref` lines of "<branch>\t<upstream>" as local branch → upstream, "" when it has none.
    static func parse(refs: String) -> [String: String] {
        var branches: [String: String] = [:]
        for line in refs.split(separator: "\n") {
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            branches[String(fields[0])] = fields.count > 1 ? String(fields[1]) : ""
        }
        return branches
    }

    static let refsFormat = ["git", "for-each-ref", "--format=%(refname:short)%09%(upstream:short)", "refs/heads/"]

    /// "lgtm/<branch>" or "lgtm/<branch>-<n>" tracking origin/<branch>: what LGTM creates when `branch` is checked out
    /// where it can't work.
    static func isOwnBranch(_ local: String, for branch: String, upstream: String?) -> Bool {
        guard upstream == "origin/\(branch)", local.hasPrefix(ownBranchPrefix + branch) else { return false }
        let suffix = local.dropFirst(ownBranchPrefix.count + branch.count)
        return suffix.isEmpty || (suffix.hasPrefix("-") && (Int(suffix.dropFirst()) ?? 0) >= 2)
    }

    /// "gcamp/fix ci" → "gcamp-fix-ci".
    static func slug(_ branch: String) -> String {
        String(branch.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-" ? $0 : "-" })
    }

    /// A PR prefers a clean lgtm-* worktree, then a clean one on `branch`, else a new one (on an `lgtm/` branch if
    /// `branch` is checked out elsewhere). Trials have no remote, so they keep their checkout even when dirty.
    static func plan(branch: String, clone: String, state: CloneState, pushesToOrigin: Bool) -> WorkingDirectory {
        let onBranch = state.worktrees.filter { $0.branch == branch }
        let base = "\(clone)/.claude/worktrees/\(ownWorktreePrefix)\(slug(branch))"
        let taken = state.occupied.union(state.worktrees.map(\.path))
        guard pushesToOrigin else {
            if let linked = onBranch.first(where: { $0.path != clone }) { return .existing(path: linked.path, branch: branch) }
            if !onBranch.isEmpty { return .existing(path: clone, branch: branch) }
            let path = freePath(base, suffix: 1, taken: taken)
            return .create(path: path, branch: branch, upstream: nil)
        }
        let usable = state.worktrees.filter { $0.path != clone && !$0.locked && !state.dirty.contains($0.path) }
        if let own = usable.first(where: { isOwn($0, for: branch, state: state) }), let ownBranch = own.branch {
            return .existing(path: own.path, branch: ownBranch)
        }
        if let linked = usable.first(where: { $0.branch == branch }) { return .existing(path: linked.path, branch: branch) }
        if onBranch.isEmpty {
            let path = freePath(base, suffix: 1, taken: taken)
            return .create(path: path, branch: branch, upstream: state.branches[branch] == nil ? branch : nil)
        }
        var suffix = 1
        while true {
            let path = suffixed(base, suffix)
            let ownBranch = suffixed("\(ownBranchPrefix)\(branch)", suffix)
            if !taken.contains(path) && state.branches[ownBranch] == nil {
                return .create(path: path, branch: ownBranch, upstream: branch)
            }
            suffix += 1
        }
    }

    /// A worktree LGTM made for `branch`: on the branch itself, or on an `lgtm/` branch tracking it.
    private static func isOwn(_ entry: WorktreeEntry, for branch: String, state: CloneState) -> Bool {
        guard URL(fileURLWithPath: entry.path).lastPathComponent.hasPrefix(ownWorktreePrefix), let local = entry.branch else {
            return false
        }
        return local == branch || (local.hasPrefix(ownBranchPrefix) && state.branches[local] == "origin/\(branch)")
    }

    private static func freePath(_ base: String, suffix: Int, taken: Set<String>) -> String {
        var suffix = suffix
        while taken.contains(suffixed(base, suffix)) { suffix += 1 }
        return suffixed(base, suffix)
    }

    /// "base" for 1, "base-2" for 2.
    private static func suffixed(_ base: String, _ suffix: Int) -> String {
        suffix == 1 ? base : "\(base)-\(suffix)"
    }
}
