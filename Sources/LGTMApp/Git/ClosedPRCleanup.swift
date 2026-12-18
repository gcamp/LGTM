import Foundation

/// Search results can omit open PRs. Confirm closure and check for branch reuse before touching disk.
struct ClosedPRCleanup: Decodable {
    struct Repository: Decodable {
        struct Head: Decodable {
            let state: String
            let headRefName: String
            let headRefOid: String
            let isCrossRepository: Bool
        }
        struct Open: Decodable { let totalCount: Int }
        let pullRequest: Head
        let pullRequests: Open
    }
    let repository: Repository

    func confirmedHead(branch: String) -> String? {
        let pr = repository.pullRequest
        guard ["CLOSED", "MERGED"].contains(pr.state), !pr.isCrossRepository,
              pr.headRefName == branch, repository.pullRequests.totalCount == 0,
              !pr.headRefOid.isEmpty else { return nil }
        return pr.headRefOid
    }

    private static let query = """
        query($owner: String!, $name: String!, $number: Int!, $branch: String!) {
          repository(owner: $owner, name: $name) {
            pullRequest(number: $number) { state headRefName headRefOid isCrossRepository }
            pullRequests(first: 1, states: [OPEN], headRefName: $branch) { totalCount }
          }
        }
        """

    @concurrent static func candidates(_ pr: RemotePR) async throws -> [CleanupWorktree] {
        guard let path = RepoLocator.cachedPaths()[pr.repo.lowercased()],
              RepoLocator.originSlug(ofCheckout: path) == pr.repo.lowercased() else { return [] }
        let clone = FilePaths.canonical(path)
        let state = try await Worktrees.read(clone: clone)
        let matches = LocalCleanup.candidates(branch: pr.headRef, clone: clone,
            worktrees: Array(state.worktrees.dropFirst()), upstreams: state.branches)
        return matches.compactMap { match in
            guard let entry = state.worktrees.first(where: { $0.path == match.worktree }),
                  !entry.locked, CleanupWorktree.managed(entry, clone: clone) else { return nil }
            return CleanupWorktree(clone: clone, entry: entry, bytes: nil, date: nil, warning: nil)
        }
    }

    @MainActor static func clean(_ pr: RemotePR, store: AppStore, hub: ReviewHub, runner: QuickActionRunner) async throws {
        let rows = try await candidates(pr)
        guard !rows.isEmpty else { return }
        let data = try await GraphQL.run(query, repo: pr.repo, ["number": pr.number, "branch": pr.headRef])
        guard let head = try GraphQL.decode(Self.self, from: data)?.confirmedHead(branch: pr.headRef) else { return }
        let target = ReviewTarget.pullRequest(pr.ref)
        let failures = await CleanupWorktree.remove(rows, requiredHead: head) { row in
            guard !GitHubWrites.dryRun, !store.mergedPRs.contains(pr.id),
                  !store.remotePRs.contains(where: { $0.id == pr.id || ($0.repo == pr.repo && $0.headRef == pr.headRef) }),
                  !runner.isBusy(target), hub.model(key: target.storageKey)?.isBusy != true,
                  !runner.runs.contains(where: { $0.isActive && FilePaths.canonical($0.directory) == row.id }),
                  let trials = try? TrialRecords.list(session: nil),
                  !trials.contains(where: { FilePaths.canonical($0.worktreePath) == row.id }),
                  !LiveSessionRegistry.sessions().contains(where: {
                      let cwd = FilePaths.canonical($0.cwd)
                      return cwd == row.id || cwd.hasPrefix(row.id + "/")
                  }) else { return true }
            if let run = ReviewDraft.load(for: target).delivery?.run {
                return store.runTracker.states[run.jobId]?.isActive ?? true
            }
            return false
        }
        for failure in failures { NSLog("LGTM: skipped cleanup for \(pr.id): \(failure)") }
    }
}
