import Foundation
import Testing
@testable import LGTMApp

@MainActor
struct ConversationPrefetchTests {
    @Test func fetchesEachUpdateOnceInOrder() async throws {
        let prefetcher = ConversationPrefetcher()
        var fetched: [Int] = []
        let old = Date(timeIntervalSince1970: 1000)
        func request(_ number: Int, updatedAt: Date = old, isCurrent: Bool = false) -> ConversationPrefetcher.Request {
            .init(PullRequestRef(repo: "o/r", number: number), updatedAt: updatedAt, isCurrent: isCurrent) { fetched.append(number) }
        }
        prefetcher.prefetch([request(1), request(2, isCurrent: true), request(3), request(4), request(5)])
        try await settle { fetched.count == 4 }
        #expect(fetched == [1, 3, 4, 5])
        // Listed again unchanged, they aren't fetched again; one that moved is.
        prefetcher.prefetch([request(1), request(3, updatedAt: old.addingTimeInterval(60)), request(4), request(5)])
        try await settle { fetched.count == 5 }
        #expect(fetched == [1, 3, 4, 5, 3])
    }

    @Test func aCachedConversationReadsBackWhole() throws {
        let reviewer = GitHubActor(login: "octocat", isBot: false, avatarURL: nil)
        let comment = ConversationComment(id: "c", author: reviewer, body: "Why?", at: Date(timeIntervalSince1970: 1234.5))
        var conversation = PRConversation(
            url: "https://github.com/o/r/pull/1", updatedAt: Date(timeIntervalSince1970: 5678.25), viewer: "me", state: "OPEN",
            isDraft: false, mergeable: "MERGEABLE")
        conversation.checks = [CheckEntry(name: "ci", state: .pending)]
        conversation.items = [TimelineItem(
            id: "i", kind: .review, at: comment.at, actor: reviewer, verdict: "COMMENTED",
            threads: [ConversationThread(id: "t", path: "a.swift", isResolved: false, isOutdated: false, hunk: ["+a"], comments: [comment])])]
        let entry = ConversationCache.Entry(conversation: conversation, fetchedAt: Date(timeIntervalSince1970: 6000.5))
        let read = try JSONDecoder().decode(ConversationCache.Entry.self, from: JSONEncoder().encode(entry))
        #expect(read.conversation == conversation && read.fetchedAt == entry.fetchedAt)
    }

    @Test func cacheFilesNeverCollide() {
        let files = [
            ConversationSubject.pullRequest(PullRequestRef(repo: "a-b/c", number: 1)), .pullRequest(PullRequestRef(repo: "a/b-c", number: 1)),
            .issue(PullRequestRef(repo: "a/b-c", number: 1)),
        ].map(ConversationCache.file)
        #expect(Set(files).count == 3)
        #expect(files[1] == "Conversations/pr~a~b-c~1.json")
    }

    private func settle(until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(20))
    }
}
