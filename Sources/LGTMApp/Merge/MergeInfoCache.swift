import SwiftUI

/// The merge sheet's GitHub data, fetched while a PR the user can merge is on screen so the sheet opens without a wait.
@MainActor
final class MergeInfoCache {
    struct Entry {
        var info: MergeInfo
        /// When the fetch started; the copy has every change made before then.
        var fetchedAt: Date
        var source: GitHubWork.Purpose
    }

    static let shared = MergeInfoCache()
    /// A copy this young can be merged on at once; an older one shows while the sheet fetches again.
    static let trustedAge: TimeInterval = 30
    static let lifetime: TimeInterval = 15 * 60

    private var entries: [String: Entry] = [:]
    private var fetches: [String: Task<Entry, Error>] = [:]
    private let fetcher: @Sendable (PullRequestRef) async throws -> MergeInfo

    init(
        fetcher: @escaping @Sendable (PullRequestRef) async throws -> MergeInfo = {
            try await MergeClient.fetch(repo: $0.repo, number: $0.number)
        }
    ) {
        self.fetcher = fetcher
    }

    func entry(for ref: PullRequestRef, now: Date = .now) -> Entry? {
        entries[ref.key].flatMap { now.timeIntervalSince($0.fetchedAt) < Self.lifetime ? $0 : nil }
    }

    func isFetching(_ ref: PullRequestRef) -> Bool {
        fetches[ref.key] != nil
    }

    /// Fetches in the background unless a fetch already runs.
    func prefetch(_ ref: PullRequestRef) {
        _ = task(for: ref, purpose: .prefetch)
    }

    /// Joins the running fetch, else starts one.
    func fetch(_ ref: PullRequestRef, purpose: GitHubWork.Purpose = .view) async throws -> Entry {
        try await task(for: ref, purpose: purpose).value
    }

    private func task(for ref: PullRequestRef, purpose: GitHubWork.Purpose) -> Task<Entry, Error> {
        let key = ref.key
        if let running = fetches[key] { return running }
        let fetcher = fetcher
        let task = Task {
            defer { fetches[key] = nil }
            let started = Date.now
            let info = try await GitHubWork.$surface.withValue(.merge) {
                try await GitHubWork.$purpose.withValue(purpose) { try await fetcher(ref) }
            }
            let entry = Entry(info: info, fetchedAt: started, source: purpose)
            entries = entries.filter { Date.now.timeIntervalSince($0.value.fetchedAt) < Self.lifetime }
            entries[key] = entry
            return entry
        }
        fetches[key] = task
        return task
    }
}

/// What a shown PR's merge sheet depends on; nil unless the page offers to merge it. Each change fetches again.
struct MergePrefetch: Hashable {
    var ref: PullRequestRef
    var updatedAt: Date
    var mergeStateStatus: String?
    var checksState: String?
    var reviewDecision: String?
    var blockedBelow: [Int]

    init?(ref: PullRequestRef?, conversation: PRConversation?) {
        guard let ref, let conversation, !conversation.isIssue, conversation.state == "OPEN", !conversation.isDraft,
              conversation.can.merge, conversation.mergeable != "CONFLICTING"
        else { return nil }
        self.ref = ref
        updatedAt = conversation.updatedAt
        mergeStateStatus = conversation.mergeStateStatus
        checksState = conversation.checksState
        reviewDecision = conversation.reviewDecision
        blockedBelow = conversation.blockedBelow.map(\.number)
    }
}

extension View {
    /// Fetches the merge sheet's data while this view shows a PR the user can merge.
    func prefetchesMergeInfo(_ ref: PullRequestRef?, conversation: PRConversation?) -> some View {
        let prefetch = MergePrefetch(ref: ref, conversation: conversation)
        return task(id: prefetch) {
            if let prefetch { MergeInfoCache.shared.prefetch(prefetch.ref) }
        }
    }
}
