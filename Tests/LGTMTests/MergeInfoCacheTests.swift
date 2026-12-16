import Foundation
import Synchronization
import Testing
@testable import LGTMApp

@MainActor
struct MergeInfoCacheTests {
    private let ref = PullRequestRef(repo: "O/R", number: 9)

    private static func info(title: String = "Cap it", headOid: String = "abc") -> MergeInfo {
        MergeInfo(
            repo: "O/R", number: 9, title: title, body: "Why", headRef: "gcamp/cap", headOid: headOid,
            settings: RepoMergeSettings(allowed: [.squash], squashTitle: "PR_TITLE", squashMessage: "PR_BODY"),
            status: MergeStatus(mergeable: "MERGEABLE", mergeStateStatus: "CLEAN"))
    }

    private final class Calls: Sendable {
        private let count = Mutex(0)
        var value: Int { count.withLock { $0 } }

        func next() -> Int {
            count.withLock { count in
                count += 1
                return count
            }
        }
    }

    /// Hands out `infos` in turn, slowly enough for a second caller to join a running fetch.
    private static func fetcher(_ infos: [MergeInfo], calls: Calls) -> @Sendable (PullRequestRef) async throws -> MergeInfo {
        { _ in
            let call = calls.next()
            try await Task.sleep(for: .milliseconds(50))
            return infos[min(call, infos.count) - 1]
        }
    }

    private static func noCleanups(_ repo: String, _ branch: String, _ headOid: String) async -> [LocalCleanup] { [] }

    @Test func aViewJoinsTheRunningPrefetchAndKeepsItsSource() async throws {
        let calls = Calls()
        let cache = MergeInfoCache(fetcher: Self.fetcher([Self.info()], calls: calls))
        cache.prefetch(ref)
        #expect(cache.isFetching(ref))
        let entry = try await cache.fetch(PullRequestRef(repo: "o/r", number: 9))
        #expect(calls.value == 1)
        #expect(entry.source == .prefetch)
        #expect(cache.entry(for: ref)?.info == Self.info())
        #expect(!cache.isFetching(ref))
        #expect(cache.entry(for: ref, now: .now.addingTimeInterval(MergeInfoCache.lifetime)) == nil)
    }

    @Test func aSheetOpensReadyFromTheCacheAndTakesTheFreshCopy() async throws {
        let calls = Calls()
        let cache = MergeInfoCache(fetcher: Self.fetcher([Self.info(), Self.info(title: "Cap it harder")], calls: calls))
        _ = try await cache.fetch(ref, purpose: .prefetch)
        let model = MergeModel(prompt: MergePrompt(repo: "O/R", number: 9, title: ""), cache: cache, findCleanups: Self.noCleanups)
        #expect(model.phase == .ready)
        #expect(model.isConfirming)
        #expect(model.loadedBy == .prefetch)
        #expect(model.subject == "Cap it (#9)")
        await model.load()
        #expect(!model.isConfirming)
        #expect(model.info?.title == "Cap it harder")
        #expect(model.subject == "Cap it harder (#9)")
    }

    @Test func aFreshCopyKeepsWhatTheUserTyped() async throws {
        let calls = Calls()
        let cache = MergeInfoCache(fetcher: Self.fetcher([Self.info(), Self.info(title: "Cap it harder")], calls: calls))
        _ = try await cache.fetch(ref, purpose: .prefetch)
        let model = MergeModel(prompt: MergePrompt(repo: "O/R", number: 9, title: ""), cache: cache, findCleanups: Self.noCleanups)
        model.subject = "Mine"
        await model.load()
        #expect(model.info?.title == "Cap it harder")
        #expect(model.subject == "Mine")
    }

    @Test func mergeIsOfferedOnlyForAnOpenPRTheViewerCanMerge() {
        var conversation = PRConversation(url: "", updatedAt: .now, viewer: "me", state: "OPEN", isDraft: false, mergeable: "MERGEABLE")
        #expect(MergePrefetch(ref: ref, conversation: conversation) == nil)
        conversation.can.merge = true
        #expect(MergePrefetch(ref: ref, conversation: conversation) != nil)
        #expect(MergePrefetch(ref: nil, conversation: conversation) == nil)
        conversation.mergeable = "CONFLICTING"
        #expect(MergePrefetch(ref: ref, conversation: conversation) == nil)
        conversation.mergeable = "MERGEABLE"
        conversation.isDraft = true
        #expect(MergePrefetch(ref: ref, conversation: conversation) == nil)
    }
}
