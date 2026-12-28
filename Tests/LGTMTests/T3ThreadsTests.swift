import Foundation
import LGTMCore
import LGTMSync
import Testing
@testable import LGTMApp

struct T3ThreadsTests {
    @Test func mapsThreadStatusToBackgroundState() {
        for status in ["preparing", "queued", "starting", "running"] {
            #expect(T3Threads.state(status: status, pendingRequests: 0) == .working)
        }
        #expect(T3Threads.state(status: "running", pendingRequests: 1) == .blocked)
        #expect(T3Threads.state(status: "waiting", pendingRequests: 0) == .blocked)
        #expect(T3Threads.state(status: "completed", pendingRequests: 0) == .idle)
        #expect(T3Threads.state(status: "idle", pendingRequests: 0) == .idle)
        for status in ["failed", "cancelled", "interrupted", "rolled_back"] {
            #expect(T3Threads.state(status: status, pendingRequests: 0) == .gone)
        }
    }

    @Test func parsesThreadShow() throws {
        let json = """
            {"thread":{"threadId":"mcp:53d1f4bf-e6d4-447b-a9e3-7f7f4d9e484e","projectId":"8dbccf94","title":"Custom Prompt",
            "status":"running","activeRunId":"run:1","providerInstanceId":"claudeAgent","model":"claude-haiku-5-5",
            "runtimeMode":"auto","branch":"trial-b","worktreePath":"/r/.claude/worktrees/lgtm-trial-b","pendingRequestCount":1,
            "runCount":2},"messages":[{"role":"user","runId":"run:1","text":"Hi"}],"error":null}
            """
        let show = try JSONDecoder().decode(T3ThreadShow.self, from: Data(json.utf8))
        #expect(show.thread.threadId == "mcp:53d1f4bf-e6d4-447b-a9e3-7f7f4d9e484e")
        #expect(show.thread.worktreePath == "/r/.claude/worktrees/lgtm-trial-b")
        #expect(show.thread.runtimeMode == "auto")
        #expect(show.error == nil)
        #expect(show.backgroundState == .blocked)
        #expect(show.thread.pendingQuestionRequestIds == nil)
        let asking = json.replacingOccurrences(of: #""runCount":2"#, with: #""runCount":2,"pendingQuestionRequestIds":["q1"]"#)
        #expect(try JSONDecoder().decode(T3ThreadShow.self, from: Data(asking.utf8)).thread.pendingQuestionRequestIds == ["q1"])
    }

    @Test func parsesThreadSend() throws {
        let sent = #"{"threadId":"mcp:a","messageId":"m","runId":"run:2","status":"queued","delivery":"queued"}"#
        #expect(try JSONDecoder().decode(T3SendResult.self, from: Data(sent.utf8)) == T3SendResult(threadId: "mcp:a", delivery: "queued"))
        let answered = #"{"threadId":"mcp:a","requestId":"r","delivery":"answered"}"#
        #expect(try JSONDecoder().decode(T3SendResult.self, from: Data(answered.utf8)).delivery == "answered")
    }

    @Test func linksAThreadWhereverItOpens() throws {
        let thread = T3Thread(environmentId: "69b134e3-6f23", threadId: "mcp:f0cc005d")
        #expect(thread.macURL?.absoluteString == "t3code://threads/69b134e3-6f23/mcp%3Af0cc005d")
        #expect(thread.phoneURL?.absoluteString == "https://app.t3.codes/threads/69b134e3-6f23/mcp%3Af0cc005d")
        let origin = try #require(URL(string: "http://127.0.0.1:3773"))
        #expect(thread.pageURL(on: origin)?.absoluteString == "http://127.0.0.1:3773/69b134e3-6f23/mcp%3Af0cc005d")
        #expect(T3Threads.thread("mcp:a", environmentId: nil) == nil)
    }

    @Test func onlyAT3QuickActionHasAThreadForThePhone() {
        var run = QuickActionRun(
            jobId: "mcp:a", action: .fixCI, target: .trial("t"), title: "T", directory: "/r", startedAt: .now, phase: .working, app: .t3)
        #expect(run.phoneThread(environmentId: "env-1")
            == .init(action: QuickAction.fixCI.title, thread: T3Thread(environmentId: "env-1", threadId: "mcp:a")))
        run.app = nil
        #expect(run.phoneThread(environmentId: "env-1") == nil)
    }

    @Test func readsTheIdProjectAddPrints() {
        let output = "Added project 8dbccf94-ae7b-4ac1-88af-9dfc0485b25b (lgtm-t3test) at /tmp/lgtm-t3test.\n"
        #expect(T3Threads.projectId(inAddOutput: output) == "8dbccf94-ae7b-4ac1-88af-9dfc0485b25b")
        #expect(T3Threads.projectId(inAddOutput: "Project already exists") == nil)
    }

    @Test func mapsLGTMModelsToT3Selections() {
        #expect(T3Threads.modelSelection(for: "haiku") == ["instanceId": "claudeAgent", "model": "claude-haiku-5-5"])
        #expect(T3Threads.modelSelection(for: "claude-sonnet-5-5") == ["instanceId": "claudeAgent", "model": "claude-sonnet-5-5"])
    }

    @Test func leavesTheModelToT3WhenNoneIsNamed() {
        #expect(T3Threads.modelSelection(for: nil) == nil)
        #expect(T3Threads.modelSelection(for: "") == nil)
        #expect(T3Threads.modelSelection(for: "gpt") == nil)
    }

    @Test func surfacesTheLineAFailingCommandPrints() {
        let notRunning = Shell.Failure(command: "t3 thread show", status: 1, stderr: "No running T3 Code server uses /x. Start T3 Code, then retry.\n")
        #expect(T3Error.from(notRunning) as? T3Error == .serverNotRunning)
        let gone = Shell.Failure(command: "t3 thread send", status: 1, stderr: "Thread mcp:x is no longer available.\n")
        #expect(T3Error.from(gone) as? T3Error == .command("Thread mcp:x is no longer available."))
    }

    @Test func readsAToolResultOrItsRefusal() throws {
        let ok: [String: Any] = ["result": ["structuredContent": ["threadId": "mcp:a"], "isError": false]]
        #expect((try T3MCPSession.toolResult(ok, tool: "t3_thread_launch") as? [String: String]) == ["threadId": "mcp:a"])
        let refusal = #"{"_tag":"OrchestratorMcpFailure","code":"runtime_mode_escalation_denied","message":"Too broad."}"#
        let refused: [String: Any] = ["result": ["content": [["type": "text", "text": refusal]], "isError": true]]
        #expect(throws: T3Error.tool(code: "runtime_mode_escalation_denied", message: "Too broad.")) {
            try T3MCPSession.toolResult(refused, tool: "t3_thread_launch")
        }
        let stream = Data("event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":2}\n\n".utf8)
        #expect(try T3MCPSession.jsonBody(stream)["id"] as? Int == 2)
    }
}

struct T3SessionMapTests {
    /// T3's two projection tables, with only the columns the lookup reads.
    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("t3-state-\(UUID().uuidString).sqlite")
        let db = try Database(path: url.path)
        try db.executeScript("""
            CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT, active_provider_thread_id TEXT, deleted_at TEXT,
                created_at TEXT, payload_json TEXT);
            CREATE TABLE orchestration_v2_projection_provider_threads (provider_thread_id TEXT PRIMARY KEY, payload_json TEXT);
            INSERT INTO orchestration_v2_projection_threads VALUES
                ('mcp:a', 'p2', NULL, '2', '{"pullRequests":[{"repository":"acme/infra","number":7}]}'),
                ('mcp:gone', 'p3', '2026-12-01', '0', '{"pullRequests":[{"repository":"acme/infra","number":7}]}'),
                ('mcp:broken', 'p4', NULL, '0', 'not json'),
                ('mcp:first', 'p5', NULL, '1', '{"pullRequests":[{"repository":"acme/infra","number":7},{"repository":"acme/infra","number":8}]}'),
                ('mcp:child', 'p6', NULL, '0', '{"lineage":{"relationshipToParent":"subagent"},"pullRequests":[{"repository":"acme/infra","number":7}]}');
            INSERT INTO orchestration_v2_projection_provider_threads VALUES
                ('p1', '{"nativeThreadRef":{"nativeId":"old-session"}}'),
                ('p2', '{"nativeThreadRef":{"nativeId":"session-a"}}'),
                ('p3', '{"nativeThreadRef":{"nativeId":"session-gone"}}'),
                ('p4', 'not json');
            """)
        return url
    }

    @Test func mapsThreadsToTheirActiveClaudeSession() throws {
        let url = try fixture()
        #expect(try T3SessionMap.sessionId(ofThread: "mcp:a", in: url) == "session-a")
        #expect(try T3SessionMap.threadId(ofSession: "session-a", in: url) == "mcp:a")
        #expect(try T3SessionMap.threadId(ofSession: "old-session", in: url) == nil)
        #expect(try T3SessionMap.threadId(ofSession: "session-gone", in: url) == nil)
        #expect(try T3SessionMap.threadId(ofSession: "plain-claude", in: url) == nil)
    }

    @Test func listsWhichSessionsT3Runs() async throws {
        let url = try fixture()
        #expect(await T3SessionMap.t3Sessions(among: ["session-a", "plain-claude", "session-gone"], in: url) == ["session-a"])
    }

    @Test func findsTheThreadsLinkedToAPullRequest() throws {
        let url = try fixture()
        #expect(try T3SessionMap.threads(linkedTo: PullRequestRef(repo: "Acme/infra", number: 7), in: url) == ["mcp:first", "mcp:a"])
        #expect(try T3SessionMap.threads(linkedTo: PullRequestRef(repo: "acme/infra", number: 9), in: url).isEmpty)
        #expect(try T3SessionMap.has("mcp:a", in: url))
        #expect(try !T3SessionMap.has("mcp:gone", in: url))
    }

    @Test func findsNothingWithoutT3() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-t3-\(UUID().uuidString).sqlite")
        #expect(try T3SessionMap.threadId(ofSession: "s", in: missing) == nil)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    @Test func anUnreadableDatabaseIsAnErrorNotAPlainClaudeSession() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("t3-bad-\(UUID().uuidString).sqlite")
        try Data(repeating: 7, count: 4096).write(to: url)
        #expect(throws: DatabaseError.self) { try T3SessionMap.threadId(ofSession: "s", in: url) }
    }

    @Test func opensReadOnly() throws {
        let url = try fixture()
        let db = try Database(path: url.path, readOnly: true)
        #expect(throws: DatabaseError.self) { try db.execute("DELETE FROM orchestration_v2_projection_threads") }
    }
}

struct AgentAppStorageTests {
    @Test func runsRecordedBeforeT3StayClaudeAfterTheMigration() throws {
        let db = try TestDatabase.make()
        try SchemaTests.rewindSnoozeBlockers(db)
        try db.executeScript("ALTER TABLE quick_action_runs DROP COLUMN agent_app; ALTER TABLE quick_action_runs DROP COLUMN verification; ALTER TABLE quick_action_runs DROP COLUMN also_targets; ALTER TABLE trials DROP COLUMN priority; ALTER TABLE trials DROP COLUMN notes; ALTER TABLE pull_requests DROP COLUMN notes; ALTER TABLE trials DROP COLUMN thread_id; ALTER TABLE pull_requests DROP COLUMN thread_id; ALTER TABLE pull_requests DROP COLUMN session_id; PRAGMA user_version = 3;")
        try db.execute(
            """
            INSERT INTO quick_action_runs (job_id, action, target, title, directory, started_at, phase)
            VALUES ('1b1e92f5', 'custom', ?, 'Old', '/t', 0, 'working')
            """, try StateCoding.json(ReviewTarget.trial("t")))
        let migrated = try Database(path: db.path)
        let runs = QuickActionRuns.load(in: migrated)
        #expect(runs.map(\.jobId) == ["1b1e92f5"])
        #expect(runs.first?.app == nil)
        #expect(runs.first?.owner == .claude)
    }

    @Test func t3RunsKeepTheirApp() throws {
        let db = try TestDatabase.make()
        let run = QuickActionRun(
            jobId: "mcp:a", sessionId: nil, action: .custom, target: .trial("t"), title: "Custom", url: nil, directory: "/t",
            sessionDirectory: "/t", projectId: nil, startedAt: TestDatabase.date, phase: .working, finishedAt: nil,
            dismissed: nil, app: .t3)
        QuickActionRuns.save([run], in: db)
        #expect(QuickActionRuns.load(in: db) == [run])
    }

    @Test func deliveriesRecordedBeforeT3DecodeAsClaude() throws {
        let old = #"{"jobId":"1b1e92f5","sessionId":"s","directory":"/r","resumed":true}"#
        let run = try JSONDecoder().decode(BackgroundRun.self, from: Data(old.utf8))
        #expect(run.owner == .claude)
        #expect(run.threadId == nil)
        let t3 = BackgroundRun(jobId: "mcp:a", sessionId: nil, directory: "/r", resumed: false, app: .t3)
        #expect(try JSONDecoder().decode(BackgroundRun.self, from: JSONEncoder().encode(t3)).threadId == "mcp:a")
    }
}

struct T3RoutingTests {
    private func context(sessionId: String?, threadId: String? = nil) -> ReviewContext {
        ReviewContext(
            target: .trial("t"), title: "t", body: "", branch: "b", baseRef: "main", repoPath: "/r", workingDirectory: "/r/w",
            sessionId: sessionId, reviewedHead: nil, pullRequest: nil, trial: nil, threadId: threadId)
    }

    @Test func followsTheThreadTheLastReviewWentTo() throws {
        #expect(try LiveSessionDelivery.thread(of: context(sessionId: "s", threadId: "mcp:a"), live: nil) == "mcp:a")
    }

    @Test func aPlainClaudeSessionIsNoThread() throws {
        let live = LiveSession(pid: 1, sessionId: UUID().uuidString, cwd: "/r/w", entrypoint: "cli")
        #expect(try LiveSessionDelivery.thread(of: context(sessionId: UUID().uuidString), live: live) == nil)
        #expect(!LiveSessionDelivery.isRunByT3(context(sessionId: UUID().uuidString), live: live))
    }

    @Test func aSessionT3StartedIsNeverResumedOutsideIt() {
        let live = LiveSession(pid: 1, sessionId: UUID().uuidString, cwd: "/r/w", entrypoint: LiveSession.t3Entrypoint)
        #expect(LiveSessionDelivery.isRunByT3(context(sessionId: nil), live: live))
    }

    @Test func neverMessagesAT3SessionOverItsSocket() {
        let live = LiveSession(pid: 1, sessionId: "s", cwd: "/r/w", entrypoint: LiveSession.t3Entrypoint, peerProtocol: 1)
        #expect(throws: LiveSessionError.self) { try LiveSessionRegistry.checkDeliverable(live) }
        let claude = LiveSession(pid: 1, sessionId: "s", cwd: "/r/w", entrypoint: "cli", peerProtocol: 1)
        #expect(throws: Never.self) { try LiveSessionRegistry.checkDeliverable(claude) }
    }

    @Test func aNewSessionOnLGTMsOwnBranchPushesToThePRsBranch() {
        let info = PullRequestInfo(
            repo: "o/r", number: 7, url: URL(string: "https://github.com/o/r/pull/7")!, headRefName: "b", headRefOid: "x",
            baseRefName: "main", isDraft: false)
        let pr = ReviewContext(
            target: .pullRequest(PullRequestRef(repo: "o/r", number: 7)), title: "", body: "", branch: "b", baseRef: "origin/main",
            repoPath: "/r", workingDirectory: "/r", sessionId: nil, reviewedHead: nil, pullRequest: info, trial: nil)
        #expect(!ReviewFormatter.newSessionNote(for: pr, localBranch: "b").contains("HEAD:"))
        #expect(ReviewFormatter.newSessionNote(for: pr, localBranch: "lgtm/b").contains("`git push origin HEAD:b`"))
    }
}

struct T3OutageTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// Records a failure `seconds` after the start; true when the outage gave up.
    private func fail(_ outages: inout T3Outages, at seconds: TimeInterval) -> Bool {
        outages.fail("t", interval: 4, now: start.addingTimeInterval(seconds))
    }

    @Test func givesUpAfterAMinuteOfFailuresAndBacksOff() {
        var outages = T3Outages()
        let first = fail(&outages, at: 0)
        #expect(!first)
        #expect(!outages.shouldPoll("t", now: start.addingTimeInterval(3)))
        #expect(outages.shouldPoll("t", now: start.addingTimeInterval(4)))
        let second = fail(&outages, at: 4)
        #expect(!second)
        #expect(!outages.shouldPoll("t", now: start.addingTimeInterval(11)))
        let third = fail(&outages, at: 12)
        #expect(!third)
        let late = fail(&outages, at: 61)
        #expect(late)
        #expect(outages.shouldPoll("t", now: start.addingTimeInterval(61)))
    }

    @Test func anAnswerResetsTheCount() {
        var outages = T3Outages()
        _ = fail(&outages, at: 0)
        _ = fail(&outages, at: 30)
        outages.succeed("t")
        let afterReset = fail(&outages, at: 61)
        #expect(!afterReset)
    }
}
