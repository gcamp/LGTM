import Foundation
import Testing
@testable import LGTMApp

struct ThreadTests {
    private let context = ReviewContext(
        target: .trial("repo-branch"), title: "Lint null compares", body: "", branch: "gcamp/lint", baseRef: "origin/main",
        repoPath: "/tmp/repo", workingDirectory: "/tmp/repo", sessionId: nil, reviewedHead: nil, pullRequest: nil, trial: nil)

    private func comment(_ shortId: String, text: String, sent: Bool = false) -> ReviewComment {
        ReviewComment(
            id: "id-\(shortId)", path: "lint.py", startKey: "n12", endKey: "n12", newStart: 12, newEnd: 12, lines: ["+x = None"],
            text: text, shortId: shortId, sentAt: sent ? .now : nil)
    }

    @Test func formatsCommentIdsFollowUpsAndTheRepliesFile() {
        let sent = comment("c1", text: "What does this check in practice?", sent: true)
        let pending = comment("c2", text: "Rename this.")
        let followUp = FollowUp(id: "f", commentId: "c1", text: "And for lists?", createdAt: .now)
        let message = ReviewFormatter.message(
            for: context, overall: "", comments: [pending], followUps: [followUp], threads: [sent, pending])
        #expect(message.hasPrefix(
            "Review from LGTM of `gcamp/lint` — Lint null compares ([open in LGTM](http://127.0.0.1:47817/trial/repo-branch))\n"))
        #expect(message.contains("[c2] lint.py:12\n```diff\n+x = None\n```\nRename this."))
        #expect(message.contains("Follow-up on [c1] (`lint.py:12`):\n> What does this check in practice?\nAnd for lists?"))
        #expect(message.contains("`lgtm reply trial_repo-branch --comment <id> --body-file - [--commit <sha>…]`"))
        #expect(message.contains("(c2, c1)"))
    }

    @Test func formatsASingleThreadFollowUp() {
        let thread = comment("c1", text: "What does this check?\nAnd why here?", sent: true)
        let followUp = FollowUp(id: "f", commentId: "c1", text: "Thanks, and lists?", createdAt: .now)
        let message = ReviewFormatter.followUp(for: context, thread: thread, followUps: [followUp])
        #expect(message.hasPrefix("Review from LGTM — follow-up on [c1] (`lint.py:12`) of `gcamp/lint` ([open in LGTM](http://127.0.0.1:47817/trial/repo-branch)):"))
        #expect(message.contains("> What does this check?\n> And why here?\n\nThanks, and lists?"))
    }

    @Test func formatsConversationReplies() {
        let reply = FollowUp(id: "f", commentId: nil, text: "Put it in the lib instead.", createdAt: .now)
        let alone = ReviewFormatter.overallReply(for: context, followUps: [reply])
        #expect(alone.hasPrefix("Review from LGTM — reply in the conversation on `gcamp/lint`"))
        #expect(alone.contains("\n\nPut it in the lib instead.\n\n"))
        #expect(alone.contains("`lgtm reply trial_repo-branch --overall --body-file - [--commit <sha>…]`"))
        let review = ReviewFormatter.message(for: context, overall: "Looks close.", comments: [], followUps: [reply], threads: [])
        #expect(review.contains("Looks close.\n\nPut it in the lib instead."))
    }

    @Test func readOnlyReviewsAskForAnswersWithoutChanges() {
        let pending = comment("c2", text: "Why not a set?")
        let message = ReviewFormatter.message(
            for: context, overall: "", comments: [pending], followUps: [], threads: [pending], access: .readOnly)
        #expect(message.contains("Please answer it; don't change any code."))
        #expect(message.contains("This review is read-only"))
        #expect(!message.contains("Address each comment with new commits"))
        let followUp = FollowUp(id: "f", commentId: "c2", text: "And a dict?", createdAt: .now)
        let reply = ReviewFormatter.followUp(for: context, thread: pending, followUps: [followUp], access: .readOnly)
        #expect(reply.contains("This review is read-only") && !reply.contains("make it with new commits"))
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
}
