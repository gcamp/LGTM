import Foundation
import LGTMCore
import Testing
@testable import LGTMApp

@MainActor
struct T3ThreadPageTests {
    private let origin = URL(string: "http://127.0.0.1:3773")!

    @Test func linksAThreadOnTheLocalServer() {
        let url = T3ThreadPage.threadURL(origin: origin, environmentId: "env-1", threadId: "mcp:a")
        #expect(url?.absoluteString == "http://127.0.0.1:3773/env-1/mcp%3Aa")
    }

    @Test func takesOnlyThisServersPairingLink() {
        let output = "Token: x\nLink: http://127.0.0.1:3773/pair#token=abc\n"
        #expect(T3ThreadPage.pairingLink(in: output, origin: origin)?.fragment() == "token=abc")
        #expect(T3ThreadPage.pairingLink(in: "http://evil.example/pair#token=abc", origin: origin) == nil)
        #expect(T3ThreadPage.pairingLink(in: "http://127.0.0.1:3774/pair#token=abc", origin: origin) == nil)
        #expect(T3ThreadPage.pairingLink(in: "http://127.0.0.1:3773/settings", origin: origin) == nil)
    }

    @Test func dismissesTheNoticeForThisEnvironmentOnly() {
        #expect(T3ThreadPage.noticeScript(environmentId: "env-1")
            == "try { localStorage.setItem(\"t3code:permission-update:v1:env-1\", 'true') } catch {}")
    }

    @Test func asksOnlyToReadAndMessageThreads() {
        let arguments = T3ThreadPage.pairingArguments(origin: origin)
        let scopes = zip(arguments, arguments.dropFirst()).filter { $0.0 == "--scope" }.map(\.1)
        #expect(scopes == ["orchestration:read", "orchestration:operate"])
    }
}

struct TrialThreadTests {
    private func trial(_ thread: String?, session: String?, in db: Database) throws -> LocalTrial {
        try TrialRecords.register(
            TrialRegistration(
                repoPath: "/r", worktreePath: "/r", branch: "b", baseRef: "origin/main", title: "T", sessionId: session, threadId: thread),
            in: db)
    }

    @Test func aTrialFollowsTheThreadOfItsLatestSession() throws {
        let db = try TestDatabase.make()
        #expect(try trial("mcp:a", session: "s1", in: db).threadId == "mcp:a")
        #expect(try trial(nil, session: "s1", in: db).threadId == "mcp:a")
        #expect(try trial(nil, session: nil, in: db).threadId == "mcp:a")
        #expect(try trial(nil, session: "s2", in: db).threadId == nil)
        #expect(ReviewContext.forTrial(try trial("mcp:b", session: "s3", in: db), projects: []).threadId == "mcp:b")
    }

    @Test func publishingHandsTheThreadToThePullRequest() throws {
        let db = try TestDatabase.make()
        let ref = PullRequestRef(repo: "o/r", number: 1)
        try PullRequestState(reviewedHead: "abc").save(repo: "o/r", number: 1, in: db)
        Publishing.handOver(try trial("mcp:a", session: "s1", in: db), to: ref, in: db)
        #expect(PullRequestState.load(repo: "o/r", number: 1, in: db)
            == PullRequestState(reviewedHead: "abc", sessionId: "s1", threadId: "mcp:a"))
    }
}
