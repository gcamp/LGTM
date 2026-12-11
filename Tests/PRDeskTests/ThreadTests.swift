import Foundation
import Testing
@testable import PRDesk

struct ThreadTests {
    private let context = ReviewContext(
        target: .trial("repo-branch"), title: "Lint null compares", body: "", branch: "gcamp/lint", baseRef: "origin/main",
        repoPath: "/tmp/repo", workingDirectory: "/tmp/repo", sessionId: nil, reviewedHead: nil, pullRequest: nil, trial: nil)

    private func comment(_ shortId: String, text: String, sent: Bool = false) -> ReviewComment {
        ReviewComment(
            id: "id-\(shortId)", path: "lint.py", startKey: "n12", endKey: "n12", newStart: 12, newEnd: 12, lines: ["+x = None"],
            text: text, shortId: shortId, sentAt: sent ? .now : nil)
    }

    @Test func parsesReplyLinesAndSkipsBrokenOnes() {
        let text = """
            {"comment":"c1","body":"It rejects null.","commits":["abc"],"at":"2026-12-11T23:43:08Z"}
            {"comment":null,"body":"Overall: done.","at":"2026-12-11T23:43:09.250Z"}
            not json
            {"comment":"[c2]","body":"   "}
            {"comment":"[c2]","body":"Bracketed id"}
            {"comment":"c3","body":"half a li
            """
        let replies = ClaudeReply.parse(text)
        #expect(replies.map(\.comment) == ["c1", nil, "c2"])
        #expect(replies[0].commits == ["abc"])
        #expect(replies[0].at != nil && replies[1].at != nil)
    }

    @Test func formatsCommentIdsFollowUpsAndTheRepliesFile() {
        let sent = comment("c1", text: "What does this check in practice?", sent: true)
        let pending = comment("c2", text: "Rename this.")
        let followUp = FollowUp(id: "f", commentId: "c1", text: "And for lists?", createdAt: .now)
        let message = ReviewFormatter.message(
            for: context, overall: "", comments: [pending], followUps: [followUp], threads: [sent, pending])
        #expect(message.hasPrefix("Review from PRDesk of `gcamp/lint`"))
        #expect(message.contains("[c2] lint.py:12\n```diff\n+x = None\n```\nRename this."))
        #expect(message.contains("Follow-up on [c1] (`lint.py:12`):\n> What does this check in practice?\nAnd for lists?"))
        #expect(message.contains(PRDeskPaths.replies(for: "trial_repo-branch").path))
        #expect(message.contains("(c2, c1)"))
    }

    @Test func formatsASingleThreadFollowUp() {
        let thread = comment("c1", text: "What does this check?\nAnd why here?", sent: true)
        let followUp = FollowUp(id: "f", commentId: "c1", text: "Thanks, and lists?", createdAt: .now)
        let message = ReviewFormatter.followUp(for: context, thread: thread, followUps: [followUp])
        #expect(message.hasPrefix("Review from PRDesk — follow-up on [c1] (`lint.py:12`) of `gcamp/lint`:"))
        #expect(message.contains("> What does this check?\n> And why here?\n\nThanks, and lists?"))
    }

    @Test func readsJobIdsFromBackgroundOutput() throws {
        #expect(try BackgroundSessions.jobId(in: "Starting background service…\nbackgrounded · 664e5bd9\n  claude agents") == "664e5bd9")
        let copied = "note: background session 664e5bd9 keeps its own saved options, so the flags you passed started a copy as "
            + "1b1e92f5.\nbackgrounded · 1b1e92f5\n"
        #expect(try BackgroundSessions.jobId(in: copied) == "1b1e92f5")
        #expect(throws: BackgroundSessionError.self) { try BackgroundSessions.jobId(in: "Workspace not trusted.") }
    }

    @Test func mapsAgentStates() throws {
        let json = """
            [{"pid":1,"id":"a","status":"busy","state":"working"},{"pid":2,"id":"b","status":"idle","state":"blocked"},
             {"pid":3,"id":"c","status":"idle","state":"done"},{"id":"d","state":"done"}]
            """
        let entries = try JSONDecoder().decode([AgentEntry].self, from: Data(json.utf8))
        #expect(entries.map(\.backgroundState) == [.working, .blocked, .idle, .gone])
    }

    @Test func decodesDraftsSavedBeforeThreads() throws {
        let json = """
            {"comments":[{"id":"x","path":"a","startKey":"n1","endKey":"n1","lines":[],"text":"hi"}],"overallComment":""}
            """
        let draft = try StateCoding.decoder().decode(ReviewDraft.self, from: Data(json.utf8))
        #expect(draft.pendingCount == 1 && draft.nextCommentNumber == 1 && draft.followUps.isEmpty && draft.delivery == nil)
    }
}
