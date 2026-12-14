import Foundation
import Testing
@testable import LGTMApp

struct ActivityTests {
    private let alice = GitHubActor(login: "alice", isBot: false)
    private let me = GitHubActor(login: "me", isBot: false)

    private func conversation(_ items: [TimelineItem]) -> PRConversation {
        var conversation = PRConversation(url: "u", updatedAt: .now, viewer: "me", state: "OPEN", isDraft: false, mergeable: "MERGEABLE")
        conversation.items = items
        return conversation
    }

    private func at(_ minutes: Double) -> Date { Date(timeIntervalSince1970: minutes * 60) }

    @Test func listsEachCommitAndEveryEventNewestFirst() {
        var push = TimelineItem(id: "C", kind: .commits, at: at(2), actor: alice)
        push.commits = [CommitEntry(oid: "b", headline: "Second", at: at(3)), CommitEntry(oid: "a", headline: "First", at: at(2))]
        var label = TimelineItem(id: "L", kind: .labeled, at: at(4), actor: alice)
        label.detail = "bug"
        let entries = ActivityEntry.all(conversation([label, push, TimelineItem(id: "R", kind: .reviewRequested, at: at(1), actor: alice)]))
        #expect(entries.map(\.id) == ["L", "Cb", "Ca", "R"])
        #expect(String(entries[0].text.characters) == "added the bug label")
    }

    @Test func scopesToWhatCameAfterTheViewersLastReview() {
        var old = TimelineItem(id: "R1", kind: .review, at: at(1), actor: me)
        old.verdict = "COMMENTED"
        var latest = TimelineItem(id: "R2", kind: .review, at: at(5), actor: me)
        latest.verdict = "APPROVED"
        let push = TimelineItem(id: "F", kind: .forcePushed, at: at(6), actor: alice)
        let recent = ActivityEntry.recent(conversation([push, latest, TimelineItem(id: "X", kind: .comment, at: at(3), actor: alice), old]))
        #expect(recent.since == "since your last review")
        #expect(recent.entries.map(\.id) == ["F"])
    }

    @Test func showsEverythingWhenTheViewerNeverReviewed() {
        let recent = ActivityEntry.recent(conversation([TimelineItem(id: "X", kind: .comment, at: at(3), actor: alice)]))
        #expect(recent.since == "since this pull request was created")
        #expect(recent.entries.count == 1)
    }

    @Test func countsAReviewsComments() {
        var review = TimelineItem(id: "R", kind: .review, at: at(1), actor: alice)
        review.verdict = "CHANGES_REQUESTED"
        let comment = ConversationComment(id: "c", author: alice, body: "x", at: at(1))
        review.threads = [ConversationThread(id: "t", path: "a", isResolved: false, isOutdated: false, hunk: [], comments: [comment])]
        let entry = ActivityEntry.all(conversation([review]))[0]
        #expect(String(entry.text.characters) == "requested changes (1 comment)")
        #expect(entry.tone == .danger)
    }
}
