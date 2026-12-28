import Foundation
import LGTMCore
@testable import LGTMSync
import Testing
@testable import LGTMApp

@MainActor
struct T3ThreadPageTests {
    private let origin = URL(string: "http://127.0.0.1:3773")!

    @Test func takesOnlyThisServersPairingLink() {
        let output = "Token: x\nLink: http://127.0.0.1:3773/pair#token=abc\n"
        #expect(T3Server.pairingLink(in: output, origin: origin)?.fragment() == "token=abc")
        #expect(T3Server.pairingLink(in: "http://evil.example/pair#token=abc", origin: origin) == nil)
        #expect(T3Server.pairingLink(in: "http://127.0.0.1:3774/pair#token=abc", origin: origin) == nil)
        #expect(T3Server.pairingLink(in: "http://127.0.0.1:3773/settings", origin: origin) == nil)
    }

    @Test func dismissesTheNoticeForThisEnvironmentOnly() {
        #expect(T3Page.noticeScript(environmentId: "env-1")
            == "try { localStorage.setItem(\"t3code:permission-update:v1:env-1\", 'true') } catch {}")
    }

    @Test func asksOnlyToReadAndMessageThreads() {
        let arguments = T3Server.pairingArguments(origin: origin, label: "L")
        let scopes = zip(arguments, arguments.dropFirst()).filter { $0.0 == "--scope" }.map(\.1)
        #expect(scopes == ["orchestration:read", "orchestration:operate"])
    }

    @Test func findsTheTailnetAddressServingTheWholeServer() {
        func served(_ site: String, path: String = "/", proxy: String = "http://127.0.0.1:3773", https: Bool = true) -> URL? {
            let port = site.split(separator: ":").last!
            let status = """
                {"TCP": {"\(port)": {"HTTPS": \(https)}}, "Web": {"\(site)": {"Handlers": {"\(path)": {"Proxy": "\(proxy)"}}}}}
                """
            return T3Server.tailnetOrigin(serving: origin, inServeStatus: status)
        }
        #expect(served("mac.tail.ts.net:443")?.absoluteString == "https://mac.tail.ts.net")
        #expect(served("mac.tail.ts.net:8443", proxy: "http://localhost:3773")?.absoluteString == "https://mac.tail.ts.net:8443")
        #expect(served("mac.tail.ts.net:443", path: "/t3") == nil)
        #expect(served("mac.tail.ts.net:443", proxy: "http://127.0.0.1:8080") == nil)
        #expect(served("mac.tail.ts.net:80", https: false) == nil)
        #expect(T3Server.tailnetOrigin(serving: origin, inServeStatus: "{}") == nil)
    }
}

@MainActor
struct ThreadPanelTests {
    private let review = ReviewTarget.trial("t1")

    @Test func theReviewKeepsItsWidthBeforeTheThread() {
        #expect(ThreadColumn.width(460, in: .infinity) == 460)
        #expect(ThreadColumn.width(900, in: .infinity) == 760)
        #expect(ThreadColumn.width(700, in: 1000) == 600)
        #expect(ThreadColumn.width(700, in: 500) == 380)
    }

    @Test func aPickedThreadStaysWithItsReviewUntilTheReviewsOwnIsAsked() {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: Preferences.showsThreadKey)
        defer { defaults.set(saved, forKey: Preferences.showsThreadKey) }
        let state = MainWindowState()
        state.showThread("action", of: review)
        #expect(state.showsThread && state.showsInspector)
        #expect(state.pickedThreadId(of: review) == "action")
        #expect(state.pickedThreadId(of: .trial("t2")) == nil)
        state.showThread(of: review)
        #expect(state.showsThread && state.pickedThreadId(of: review) == nil)
        state.showThread("action", of: review)
        state.toggleThread()
        #expect(!state.showsThread && state.showsInspector && state.pickedThreadId(of: review) == nil)
        #expect(state.minWidth(hasThreadPanel: true) == 1000)
        state.toggleThread()
        #expect(state.minWidth(hasThreadPanel: true) == 1360)
        state.showsInspector = false
        #expect(state.minWidth(hasThreadPanel: true) == 1070)
        #expect(state.minWidth(hasThreadPanel: false) == 1000)
    }

    @Test func claudeWorkHasNoThreadPanel() {
        #expect(!AgentApp.claude.hasThreadPanel)
        #expect(AgentApp.t3.hasThreadPanel == T3Home.isInstalled)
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
