import Foundation
import Testing
import LGTMSync
@testable import LGTMApp

struct InboxThreadTests {
    private func item(_ kind: InboxSubjectKind, number: Int? = 7, reason: String = "mention") -> InboxItem {
        InboxItem(
            id: "1", reason: reason, kind: kind, title: "Thread", repo: "o/r", number: number,
            url: URL(string: "https://github.com/o/r")!, updatedAt: Date(timeIntervalSince1970: 0), unread: true)
    }

    private func conversation(state: String, isDraft: Bool = false, isIssue: Bool = false, reason: String? = nil) -> PRConversation {
        PRConversation(
            url: "u", updatedAt: .now, viewer: "me", state: state, isDraft: isDraft, isIssue: isIssue, stateReason: reason,
            mergeable: "UNKNOWN")
    }

    @Test func prefetchStartsAtTheSelectionAndFavoursThreadsBelowIt() {
        let list = (0..<8).map { index in
            InboxItem(
                id: "\(index)", reason: "mention", kind: index == 5 ? .release : .pullRequest, title: "T", repo: "o/r",
                number: index == 5 ? nil : index, url: URL(string: "https://github.com/o/r")!,
                updatedAt: Date(timeIntervalSince1970: 0), unread: true)
        }
        #expect(InboxThreadModel.prefetchOrder(list, around: "3").map(\.id) == ["3", "4", "2", "6", "1", "7", "0"])
        #expect(InboxThreadModel.prefetchOrder(list, around: nil).map(\.id) == ["0", "1", "2", "3", "4", "6", "7"])
    }

    @Test func onlyPullRequestsAndIssuesHaveAConversation() {
        let ref = PullRequestRef(repo: "o/r", number: 7)
        #expect(InboxSubject(item(.pullRequest)) == .pullRequest(ref))
        #expect(InboxSubject(item(.issue)) == .issue(ref))
        #expect(InboxSubject(item(.issue, number: nil)) == .summary)
        for kind in [InboxSubjectKind.release, .discussion, .commit, .checkSuite, .securityAlert, .other] {
            #expect(InboxSubject(item(kind, number: nil)) == .summary)
        }
        #expect(InboxSubject(item(.pullRequest)).key != InboxSubject(item(.issue)).key)
        #expect(InboxSubject(item(.release, number: nil)).key == nil)
    }

    @Test func theHeaderPillFollowsTheStateAndAnIssuesCloseReason() {
        #expect(InboxThreadHeader.state(of: conversation(state: "OPEN")) == "open")
        #expect(InboxThreadHeader.state(of: conversation(state: "OPEN", isDraft: true)) == "draft")
        #expect(InboxThreadHeader.state(of: conversation(state: "MERGED")) == "merged")
        #expect(InboxThreadHeader.state(of: conversation(state: "CLOSED")) == "closed")
        #expect(InboxThreadHeader.state(of: conversation(state: "CLOSED", isIssue: true, reason: "COMPLETED")) == "completed")
        #expect(InboxThreadHeader.state(of: conversation(state: "CLOSED", isIssue: true, reason: "NOT_PLANNED")) == "not-planned")
    }

    @Test func theHeaderSaysWhereTheThreadIsAndWhyItIsInTheInbox() {
        var pr = conversation(state: "OPEN")
        pr.title = "Fresh title"
        pr.headRef = "feature"
        pr.baseRef = "main"
        pr.author = GitHubActor(login: "alice", isBot: false, avatarURL: "https://a")
        let header = InboxThreadHeader.make(item(.pullRequest, reason: "review_requested"), conversation: pr, key: "k")
        #expect(header.title == "Fresh title" && header.number == "#7" && header.state == "open")
        #expect(header.meta.map(\.text).prefix(4) == ["o/r", "feature → main", "alice", "Review requested"])
        #expect(header.meta[1].copy == "feature" && header.meta[2].avatar == "https://a")
        let issue = InboxThreadHeader.make(item(.issue), conversation: conversation(state: "OPEN", isIssue: true), key: "k")
        #expect(issue.title == "Thread" && !issue.meta.contains { $0.copy != nil })
    }

    @Test func anIssuesKeyNamesItsIssue() {
        let key = InboxSubject(item(.issue)).key ?? ""
        #expect(InboxSubject.issue(key: key) == PullRequestRef(repo: "o/r", number: 7))
        #expect(InboxSubject.issue(key: InboxSubject(item(.pullRequest)).key ?? "") == nil)
        #expect(InboxSubject.issue(key: "inbox:issue:o/r#x") == nil)
        #expect(InboxSubject.issue(key: "o/r#7") == nil)
    }

    /// The phone gets the issue's page with no diff, and no age that would change its copy every minute.
    @MainActor @Test func thePhonesCopyOfAnIssueHasNoDiffOrAge() throws {
        let model = ConversationModel()
        var issue = conversation(state: "OPEN", isIssue: true)
        issue.title = "Crash"
        model.simulate(issue)
        let review = try #require(RemotePublisher.issueDocument(item(.issue), model: model, key: "inbox:issue:o/r#7"))
        #expect(review.diff?["diffless"] == .bool(true) && review.diff?["patch"] == nil)
        #expect(review.header?["title"]?.stringValue == "Crash")
        #expect(review.header?["meta"]?.arrayValue?.contains { $0["text"]?.stringValue?.hasPrefix("updated") == true } == false)
        #expect(review.timeline?["conversation"] != nil)
        #expect(RemotePublisher.issueDocument(item(.issue), model: ConversationModel(), key: "k") == nil)
    }

    @Test func parsesAnIssuesConversation() throws {
        let fixture = """
            {"data": {"viewer": {"login": "me"}, "repository": {"issue": {
              "url": "https://github.com/o/r/issues/3", "updatedAt": "2026-12-05T10:00:00Z", "state": "CLOSED",
              "stateReason": "NOT_PLANNED", "title": "Crash", "body": "It crashes.",
              "author": {"login": "alice", "__typename": "User"},
              "labels": {"nodes": [{"name": "stale", "color": "ededed"}]},
              "timelineItems": {"nodes": [
                {"__typename": "IssueComment", "id": "I1", "author": {"login": "bob", "__typename": "User"},
                 "body": "Same here", "createdAt": "2026-12-01T10:00:00Z", "url": "i1"},
                {"__typename": "LabeledEvent", "id": "L1", "createdAt": "2026-12-02T10:00:00Z",
                 "actor": {"login": "bot", "__typename": "Bot"}, "label": {"name": "stale", "color": "ededed"}},
                {"__typename": "ClosedEvent", "id": "E1", "createdAt": "2026-12-03T10:00:00Z",
                 "actor": {"login": "bot", "__typename": "Bot"}, "url": "e1", "stateReason": "NOT_PLANNED"}]}
            }}}}
            """
        let issue = try ConversationClient.parseIssue(Data(fixture.utf8))
        #expect(issue.isIssue && issue.state == "CLOSED" && issue.stateReason == "NOT_PLANNED")
        #expect(issue.title == "Crash" && issue.body == "It crashes." && issue.author?.login == "alice")
        #expect(issue.labels == [PRLabel(name: "stale", color: "ededed")] && issue.checks.isEmpty && issue.reviewers.isEmpty)
        #expect(issue.items.map(\.id) == ["E1", "L1", "I1"])
        #expect(issue.items.first?.kind == .closed && issue.items.first?.detail == "NOT_PLANNED")
        #expect(issue.items.first?.actor?.isBot == true)
    }
}
