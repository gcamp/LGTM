import Foundation

/// Stacks that hold trials: each review's branch merges into the branch of the one below it, whether that is a trial or
/// a published PR. Stacks of PRs alone are GitHub's, which reports them on each PR.
struct ReviewStacks: Hashable, Sendable {
    /// What a checkout says about GitHub, read from its `.git`.
    struct Origin: Hashable, Sendable {
        var repo: String?
        /// "main": nothing is stacked on it, even with a release PR open from it.
        var defaultBranch: String?

        static func read(_ repoPath: String) -> Origin {
            Origin(repo: GitHubRemote.originRepo(ofCheckout: repoPath), defaultBranch: GitHubRemote.defaultBranch(ofCheckout: repoPath))
        }
    }

    private struct Branch: Hashable {
        var repo: String
        var name: String
    }

    private var chains: [ReviewTarget: [ProjectItem]] = [:]
    private var slots: [ReviewTarget: StackSlot] = [:]
    private var keys: [ReviewTarget: String] = [:]

    init() {}

    /// `origins` by `LocalTrial.repoPath`. PRs a trial mirrors are left out, since the trial stands for them.
    init(trials: [LocalTrial], pullRequests: [RemotePR], origins: [String: Origin]) {
        let mirrored = Set(trials.compactMap(\.draftPullRequest))
        let items = trials.map(ProjectItem.trial) + pullRequests.filter { !mirrored.contains($0.ref) }.map(ProjectItem.pullRequest)
        let trunks = Set(origins.values.compactMap { origin -> Branch? in
            guard let repo = origin.repo, let name = origin.defaultBranch else { return nil }
            return Branch(repo: repo.lowercased(), name: name)
        })
        let heads = Dictionary(items.map { (Self.head(of: $0, origins), $0) }, uniquingKeysWith: { first, _ in first })
        var below: [ReviewTarget: ProjectItem] = [:]
        var above: [ReviewTarget: [ProjectItem]] = [:]
        for item in items {
            guard let base = Self.base(of: item, origins), !trunks.contains(base), let lower = heads[base], lower.target != item.target
            else { continue }
            below[item.target] = lower
            above[lower.target, default: []].append(item)
        }
        for trial in trials {
            let item = ProjectItem.trial(trial)
            let lower = Self.descend(from: item, below)
            guard let root = lower.first, lower.count > 1 || above[item.target] != nil else { continue }
            add(root, below: below, above: above)
        }
    }

    /// Fills in every review built on `root`, unless a trial before did.
    private mutating func add(_ root: ProjectItem, below: [ReviewTarget: ProjectItem], above: [ReviewTarget: [ProjectItem]]) {
        guard keys[root.target] == nil else { return }
        let key = Self.gitHubKey(root) ?? "stack:\(root.target.storageKey)"
        var pending = [root]
        while let item = pending.popLast() {
            guard keys[item.target] == nil else { continue }
            keys[item.target] = key
            pending += above[item.target] ?? []
            let chain = Self.climb(Self.descend(from: item, below), above)
            guard chain.contains(where: { $0.pullRequest == nil }), let index = chain.firstIndex(of: item) else { continue }
            // GitHub still counts the merged PRs under the lowest one listed.
            let merged = chain[0].pullRequest?.stack.map { max($0.position - 1, 0) } ?? 0
            chains[item.target] = chain
            slots[item.target] = StackSlot(position: merged + index + 1, size: merged + chain.count)
        }
    }

    /// `item` and what it builds on, bottom first.
    private static func descend(from item: ProjectItem, _ below: [ReviewTarget: ProjectItem]) -> [ProjectItem] {
        var chain = [item]
        var seen: Set<ReviewTarget> = [item.target]
        while let lower = below[chain[0].target], seen.insert(lower.target).inserted { chain.insert(lower, at: 0) }
        return chain
    }

    /// `chain` with what builds on its top. Where several do, the stack goes on with GitHub's next PR, else the oldest.
    private static func climb(_ chain: [ProjectItem], _ above: [ReviewTarget: [ProjectItem]]) -> [ProjectItem] {
        var chain = chain
        var seen = Set(chain.map(\.target))
        while let top = chain.last, let candidates = above[top.target] {
            let stack = gitHubKey(top)
            let next = candidates.first { stack != nil && gitHubKey($0) == stack } ?? candidates.min { ($0.date, $0.member.key) < ($1.date, $1.member.key) }
            guard let next, seen.insert(next.target).inserted else { break }
            chain.append(next)
        }
        return chain
    }

    private static func head(of item: ProjectItem, _ origins: [String: Origin]) -> Branch {
        switch item {
        case .trial(let trial): Branch(repo: repo(of: trial, origins), name: trial.branch)
        case .pullRequest(let pr): Branch(repo: pr.repo.lowercased(), name: pr.headRef)
        }
    }

    private static func base(of item: ProjectItem, _ origins: [String: Origin]) -> Branch? {
        switch item {
        case .trial(let trial): Branch(repo: repo(of: trial, origins), name: Publishing.baseBranch(trial.baseRef))
        case .pullRequest(let pr): pr.baseRef.map { Branch(repo: pr.repo.lowercased(), name: $0) }
        }
    }

    private static func repo(of trial: LocalTrial, _ origins: [String: Origin]) -> String {
        origins[trial.repoPath]?.repo?.lowercased() ?? trial.repoPath
    }

    private static func gitHubKey(_ item: ProjectItem) -> String? {
        guard let pr = item.pullRequest, let number = pr.stack?.number else { return nil }
        return "\(pr.repo.lowercased())#\(number)"
    }

    // MARK: - Reading

    /// The reviews of `target`'s stack, bottom first; empty when no trial is in it.
    func chain(of target: ReviewTarget) -> [ProjectItem] { chains[target] ?? [] }

    /// Where the review sits, counting trials; for a stack without any, where GitHub says it does.
    func slot(of item: ProjectItem) -> StackSlot? { slots[item.target] ?? item.pullRequest?.stack }

    /// The same for every review of a stack, including those that branch off it.
    func key(of item: ProjectItem) -> String? { keys[item.target] ?? Self.gitHubKey(item) }

    /// Its stack and where it sits in it; nil in none.
    func place(of item: ProjectItem) -> (stack: String, position: Int)? {
        key(of: item).map { ($0, slot(of: item)?.position ?? 0) }
    }

    /// Moves each stack's reviews to where its first one sits, top first.
    func keepingTogether(_ items: [ProjectItem]) -> [ProjectItem] {
        StackSlot.keepingTogether(items, place: place(of:))
    }
}

/// The stack a review's header shows when trials are in it, as the page takes it.
struct StackDocument: Codable, Hashable, Sendable {
    struct Entry: Codable, Hashable, Sendable {
        var title: String
        var subtitle: String        // "#12 · branch", or a trial's branch
        var state: String           // trial, draft, open, merged or closed
        var key: String?            // the review to open, for one the sidebar lists
        var url: String?
        var isCurrent = false
    }

    var title: String               // "Stack", or "Stack #9" once GitHub has part of it
    var label: String               // "2/3"
    var base: String
    var entries: [Entry]            // bottom first

    /// Nil when no trial is in the review's stack. `gitHub` is the lowest PR's stack, for the merged ones under it.
    init?(of target: ReviewTarget, in stacks: ReviewStacks, gitHub: PullRequestStack?) {
        let chain = stacks.chain(of: target)
        guard let bottom = chain.first, let item = chain.first(where: { $0.target == target }), let slot = stacks.slot(of: item)
        else { return nil }
        label = slot.label
        entries = chain.map { Entry($0, isCurrent: $0.target == target) }
        title = "Stack"
        switch bottom {
        case .trial(let trial): base = Publishing.baseBranch(trial.baseRef)
        case .pullRequest(let pr):
            if let number = pr.stack?.number ?? gitHub?.number { title = "Stack #\(number)" }
            base = gitHub?.base ?? pr.baseRef ?? ""
            entries = (gitHub?.entries.prefix { $0.number != pr.number } ?? []).map(Entry.init) + entries
        }
    }
}

extension StackDocument.Entry {
    init(_ item: ProjectItem, isCurrent: Bool) {
        switch item {
        case .trial(let trial): self.init(title: trial.title, subtitle: trial.branch, state: "trial")
        case .pullRequest(let pr):
            self.init(title: pr.title, subtitle: "#\(pr.number) · \(pr.headRef)", state: pr.isDraft ? "draft" : "open", url: pr.url.absoluteString)
        }
        key = item.target.storageKey
        self.isCurrent = isCurrent
    }

    init(_ entry: PullRequestStack.Entry) {
        self.init(
            title: entry.title, subtitle: "#\(entry.number) · \(entry.headRef)",
            state: entry.isOpen ? (entry.isDraft ? "draft" : "open") : entry.state.lowercased(), url: entry.url)
    }
}
