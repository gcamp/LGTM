import Darwin
import Foundation
import LGTMCore

/// Where T3 Code keeps its state: `$T3CODE_HOME` or ~/.t3, the server's own files under userdata.
enum T3Home {
    static var base: URL {
        ProcessInfo.processInfo.environment["T3CODE_HOME"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".t3")
    }

    static var userdata: URL { base.appendingPathComponent("userdata") }
    static var stateDatabase: URL { userdata.appendingPathComponent("statev2.sqlite") }
    static var serverRuntime: URL { userdata.appendingPathComponent("server-runtime.json") }

    /// The id T3's thread links name this machine's environment by.
    static func environmentId() -> String? {
        let text = try? String(contentsOf: userdata.appendingPathComponent("environment-id"), encoding: .utf8)
        return text.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

enum T3Error: LocalizedError, Equatable {
    case serverNotRunning
    /// The token was refused: expired, revoked, or unknown to this server.
    case unauthorized
    case waitingOnQuestion
    /// The one line a failing `t3` command printed.
    case command(String)
    /// An MCP tool's refusal, with T3's code for it.
    case tool(code: String?, message: String)
    case unexpected(String)

    var errorDescription: String? {
        switch self {
        case .serverNotRunning: "T3 Code isn't running. Start T3 Code, then retry."
        case .unauthorized: "T3 Code refused LGTM's token."
        case .waitingOnQuestion: "The T3 thread is waiting on a question; answer it in T3, then send again"
        case .command(let line): line
        case .tool(_, let message): message
        case .unexpected(let detail): "T3 Code answered unexpectedly (\(detail))"
        }
    }

    /// The error a failed `t3` call stands for; T3 prints one line on stderr.
    static func from(_ error: Error) -> Error {
        guard let failure = error as? Shell.Failure else { return error }
        let line = failure.message.split(whereSeparator: \.isNewline).first.map(String.init) ?? failure.description
        return line.contains("No running T3 Code server") ? T3Error.serverNotRunning : T3Error.command(line)
    }
}

/// The running T3 server, found the way the `t3` CLI finds it: its runtime record, while its process lives.
enum T3Server {
    private struct Runtime: Decodable {
        var pid: Int32
        var origin: String
    }

    /// A killed server leaves its record behind, and another process may own its port by now.
    static func origin(record: URL = T3Home.serverRuntime) throws -> URL {
        guard let data = try? Data(contentsOf: record), let runtime = try? JSONDecoder().decode(Runtime.self, from: data),
              LiveSessionRegistry.isRunning(runtime.pid), let origin = URL(string: runtime.origin)
        else { throw T3Error.serverNotRunning }
        return origin
    }
}

/// What `t3 thread show --json` prints.
struct T3ThreadShow: Decodable, Hashable, Sendable {
    struct Thread: Decodable, Hashable, Sendable {
        var threadId: String
        var status: String
        var pendingRequestCount: Int?
        var worktreePath: String?
        var branch: String?
        var runtimeMode: String?
        var pendingQuestionRequestIds: [String]?
    }

    var thread: Thread
    var error: String?

    var backgroundState: BackgroundState {
        T3Threads.state(status: thread.status, pendingRequests: thread.pendingRequestCount ?? 0)
    }
}

/// What `t3 thread send --json` prints: "started", "queued" or "steered", or "answered" when it answered a question.
struct T3SendResult: Decodable, Hashable, Sendable {
    var threadId: String
    var delivery: String
}

/// One poll of a T3 thread: its state, or why T3 couldn't be asked.
enum T3ThreadPoll: Equatable, Sendable {
    case state(BackgroundState)
    case unreachable(String)
}

/// Consecutive polls T3 couldn't answer, per thread: after a minute of them the run counts as gone, and polls back off.
struct T3Outages {
    static let giveUpAfter: TimeInterval = 60
    static let maxBackoff: TimeInterval = 60
    private var failures: [String: (first: Date, count: Int, next: Date)] = [:]

    /// Whether to ask T3 about `threadId` now, or wait out its backoff.
    func shouldPoll(_ threadId: String, now: Date = .now) -> Bool {
        failures[threadId].map { now >= $0.next } ?? true
    }

    /// Records a failure; true once the thread has failed for long enough to give up on it.
    mutating func fail(_ threadId: String, interval: TimeInterval, now: Date = .now) -> Bool {
        var entry = failures[threadId] ?? (first: now, count: 0, next: now)
        entry.count += 1
        entry.next = now.addingTimeInterval(min(interval * pow(2, Double(entry.count - 1)), Self.maxBackoff))
        failures[threadId] = entry
        guard entry.count >= 3, now.timeIntervalSince(entry.first) >= Self.giveUpAfter else { return false }
        failures[threadId] = nil
        return true
    }

    mutating func succeed(_ threadId: String) {
        failures[threadId] = nil
    }
}

/// Starts, follows, messages and opens T3 Code threads that run Claude.
enum T3Threads {
    static let provider = "claudeAgent"
    static let defaultModel = "claude-opus-5-5"
    /// LGTM's model names to T3's Claude slugs; a full slug passes through.
    static let modelSlugs = [
        "opus": "claude-opus-5-5", "sonnet": "claude-sonnet-5-5", "fable": "claude-fable-5-2", "haiku": "claude-haiku-5-5",
    ]

    static func modelSlug(for model: String?) -> String {
        guard let model = model?.lowercased(), !model.isEmpty else { return defaultModel }
        return model.hasPrefix("claude-") ? model : modelSlugs[model] ?? defaultModel
    }

    static func state(status: String, pendingRequests: Int) -> BackgroundState {
        switch status {
        case "preparing", "queued", "starting", "running": pendingRequests > 0 ? .blocked : .working
        case "waiting": .blocked
        case "completed", "idle": .idle
        default: .gone
        }
    }

    /// `t3code://threads/<environment>/<thread>`; thread ids hold a colon, so they are percent-encoded.
    static func threadURL(environmentId: String, threadId: String) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let thread = threadId.addingPercentEncoding(withAllowedCharacters: allowed),
              let environment = environmentId.addingPercentEncoding(withAllowedCharacters: allowed)
        else { return nil }
        return URL(string: "t3code://threads/\(environment)/\(thread)")
    }

    /// The id in "Added project <uuid> (<title>) at <path>.", what `t3 project add` prints.
    static func projectId(inAddOutput output: String) -> String? {
        output.firstMatch(of: #/Added project ([0-9A-Za-z-]+) /#).map { String($0.1) }
    }

    // MARK: - Commands

    /// Starts a thread in LGTM's `worktree` of `clone`, whose first turn is `message`: in auto mode through LGTM's
    /// connection to T3, else supervised with a short-lived token.
    static func start(message: String, worktree: String, clone: String, title: String, model: String?) async throws -> BackgroundRun {
        let launch = Launch(message: message, title: title, worktree: worktree, clone: clone, model: model)
        var threadId: String?
        if let connection = T3ConnectionStore.live.load() {
            threadId = try await launchConnected(launch, token: connection.token)
        }
        if threadId == nil { threadId = try await launchSupervised(launch) }
        guard let threadId else { throw T3Error.unexpected("no thread id") }
        return BackgroundRun(
            jobId: threadId, sessionId: await lookUpSessionId(ofThread: threadId), directory: worktree, resumed: false, app: .t3)
    }

    /// A thread T3 no longer has is gone; any other failure, like T3 not running, is unreachable with T3's reason.
    static func state(of threadId: String) async -> T3ThreadPoll {
        do {
            return .state(try await show(threadId).backgroundState)
        } catch T3Error.command(let line) where line.contains("no longer available") || line.contains("not found") {
            return .state(.gone)
        } catch {
            return .unreachable(error.userMessage)
        }
    }

    /// Refuses to send to a thread waiting on a question: `t3 thread send` would make the review its answer.
    static func sendReview(_ message: String, to threadId: String) async throws -> T3SendResult {
        let thread = try await show(threadId).thread
        guard thread.pendingQuestionRequestIds?.isEmpty ?? true else { throw T3Error.waitingOnQuestion }
        return try await send(message, to: threadId)
    }

    static func show(_ threadId: String) async throws -> T3ThreadShow {
        let output = try await t3(["thread", "show", threadId, "--messages", "0", "--json"])
        do {
            return try JSONDecoder().decode(T3ThreadShow.self, from: Data(output.utf8))
        } catch {
            throw T3Error.unexpected("thread show: \(output.prefix(200))")
        }
    }

    /// Queued as the next turn of a busy thread; a thread waiting on a question gets it as the answer.
    static func send(_ message: String, to threadId: String) async throws -> T3SendResult {
        let output = try await t3(["thread", "send", threadId, "-", "--json"], stdin: message)
        do {
            return try JSONDecoder().decode(T3SendResult.self, from: Data(output.utf8))
        } catch {
            throw T3Error.unexpected("thread send: \(output.prefix(200))")
        }
    }

    static func open(_ threadId: String) async throws {
        guard let environmentId = T3Home.environmentId(), let url = threadURL(environmentId: environmentId, threadId: threadId) else {
            throw T3Error.unexpected("no environment id in \(T3Home.userdata.path)")
        }
        try await Shell.run(["open", url.absoluteString])
    }

    @discardableResult
    static func t3(_ args: [String], stdin: String? = nil) async throws -> String {
        do {
            return try await Shell.run(["t3"] + args, stdin: stdin, environment: .withoutClaudeSession)
        } catch {
            throw T3Error.from(error)
        }
    }

    // MARK: - Launching

    private struct Launch {
        var message: String
        var title: String
        var worktree: String
        var clone: String
        var model: String?
    }

    /// Nil when T3 refused the stored connection, which is then deleted so the caller falls back.
    private static func launchConnected(_ launch: Launch, token: String) async throws -> String? {
        do {
            let session = try await T3MCPSession.connect(token: token)
            let projectId = try await projectId(for: launch.clone, in: session)
            return try await session.call("t3_thread_launch", arguments(launch, projectId: projectId, mode: "auto"), as: Launched.self)
                .threadId
        } catch {
            guard let reason = T3OAuth.discardReason(for: error) else { throw error }
            T3ConnectionStore.live.delete()
            await T3ConnectionModel.shared.lost(reason)
            return nil
        }
    }

    /// A token from `t3 auth session issue` is capped at approval-required, so the thread runs supervised.
    private static func launchSupervised(_ launch: Launch) async throws -> String {
        let session = try await T3MCPSession.connect()
        do {
            let projectId = try await projectId(for: launch.clone, in: session)
            let threadId = try await session.call(
                "t3_thread_launch", arguments(launch, projectId: projectId, mode: nil), as: Launched.self
            ).threadId
            await session.close()
            return threadId
        } catch {
            await session.close()
            throw error
        }
    }

    private static func arguments(_ launch: Launch, projectId: String, mode: String?) -> [String: Any] {
        var arguments: [String: Any] = [
            "projectId": projectId, "title": launch.title, "message": launch.message,
            "workspaceStrategy": ["type": "existing_worktree", "worktreePath": launch.worktree],
            "modelSelection": ["instanceId": provider, "model": modelSlug(for: launch.model)],
        ]
        arguments["runtimeMode"] = mode
        return arguments
    }

    /// The T3 project whose folder is `clone`, added when there is none.
    private static func projectId(for clone: String, in session: T3MCPSession) async throws -> String {
        let root = FilePaths.canonical(clone)
        var cursor: Int? = 0
        while let page = cursor {
            let list = try await session.call("t3_project_list", ["cursor": page, "limit": 100], as: ProjectList.self)
            if let project = list.projects.first(where: { FilePaths.canonical($0.workspaceRoot) == root }) { return project.id }
            cursor = list.nextCursor
        }
        let output = try await t3(["project", "add", root])
        guard let id = projectId(inAddOutput: output) else { throw T3Error.unexpected("project add: \(output.prefix(200))") }
        return id
    }

    /// T3 records the thread's Claude session a moment after the launch returns.
    private static func lookUpSessionId(ofThread threadId: String) async -> String? {
        for _ in 0..<20 {
            if let sessionId = try? T3SessionMap.sessionId(ofThread: threadId) { return sessionId }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return nil
    }

    private struct ProjectList: Decodable {
        struct Project: Decodable {
            var id: String
            var workspaceRoot: String
        }
        var projects: [Project]
        var nextCursor: Int?
    }

    private struct Launched: Decodable {
        var threadId: String
    }
}

/// One MCP session with the running T3 server, signed in with a token issued for it alone and revoked after.
struct T3MCPSession: Sendable {
    let endpoint: URL
    private let origin: URL
    private let token: String
    private let sessionId: String?
    /// A token issued for this session alone, revoked by `close()`; LGTM's stored connection is not.
    private let ownsToken: Bool

    /// Both scopes T3 asks of an MCP client that starts threads; the subject is the one `/mcp` accepts.
    static let tokenArguments = [
        "auth", "session", "issue", "--ttl", "5m", "--label", "lgtm", "--token-only", "--subject", "mcp-client",
        "--scope", "orchestration:read", "--scope", "orchestration:operate",
    ]

    /// With `token`, signs in with LGTM's stored connection; without, with a short-lived token issued now.
    static func connect(token stored: String? = nil) async throws -> T3MCPSession {
        let origin = try T3Server.origin()
        var token = stored ?? ""
        if stored == nil { token = try await T3Threads.t3(tokenArguments).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !token.isEmpty else { throw T3Error.unexpected("auth session issue printed no token") }
        let endpoint = origin.appendingPathComponent("mcp")
        let initialize: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": [
                "protocolVersion": "2025-06-18", "capabilities": [String: Any](),
                "clientInfo": ["name": AppName.display, "version": "1"],
            ],
        ]
        do {
            let (_, response) = try await post(initialize, to: endpoint, token: token, sessionId: nil)
            let sessionId = response.value(forHTTPHeaderField: "Mcp-Session-Id")
            _ = try await post(
                ["jsonrpc": "2.0", "method": "notifications/initialized"], to: endpoint, token: token, sessionId: sessionId)
            return T3MCPSession(endpoint: endpoint, origin: origin, token: token, sessionId: sessionId, ownsToken: stored == nil)
        } catch {
            // Only a token issued for this session goes; the stored connection survives a transient failure.
            if stored == nil { try? await T3OAuthFlow.revoke(token, origin: origin) }
            throw error
        }
    }

    /// The tool's structured result decoded as `type`; a tool error throws `T3Error.tool`.
    func call<T: Decodable>(_ tool: String, _ arguments: [String: Any], as type: T.Type) async throws -> T {
        let request: [String: Any] = [
            "jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": tool, "arguments": arguments],
        ]
        let (data, _) = try await Self.post(request, to: endpoint, token: token, sessionId: sessionId)
        let result = try Self.toolResult(Self.jsonBody(data), tool: tool)
        do {
            return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: result))
        } catch {
            throw T3Error.unexpected("\(tool) returned \(String(describing: result).prefix(200))")
        }
    }

    /// Ends a short-lived token's session now rather than when it expires.
    func close() async {
        guard ownsToken else { return }
        try? await T3OAuthFlow.revoke(token, origin: origin)
    }

    /// The structured content of a `tools/call` response, or the error it carries.
    static func toolResult(_ body: [String: Any], tool: String) throws -> Any {
        if let error = body["error"] as? [String: Any] {
            throw T3Error.tool(code: nil, message: error["message"] as? String ?? "\(tool) failed")
        }
        guard let result = body["result"] as? [String: Any] else { throw T3Error.unexpected("\(tool): no result") }
        let text = (result["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n")
        if result["isError"] as? Bool == true {
            let failure = text.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String: Any]
            throw T3Error.tool(code: failure?["code"] as? String, message: failure?["message"] as? String ?? text ?? "\(tool) failed")
        }
        if let structured = result["structuredContent"] { return structured }
        guard let text, let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else {
            throw T3Error.unexpected("\(tool): no structured result")
        }
        return parsed
    }

    /// A JSON response, or the last `data:` line of a server-sent event stream.
    static func jsonBody(_ data: Data) throws -> [String: Any] {
        let text = String(decoding: data, as: UTF8.self)
        let json = text.hasPrefix("{") ? text
            : text.split(whereSeparator: \.isNewline).last { $0.hasPrefix("data:") }.map { String($0.dropFirst(5)) } ?? text
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw T3Error.unexpected("not JSON: \(text.prefix(200))")
        }
        return object
    }

    private static func post(
        _ body: [String: Any], to endpoint: URL, token: String, sessionId: String?
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let sessionId { request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id") }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw T3Error.serverNotRunning
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw T3Error.unauthorized }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(status) else {
            throw T3Error.unexpected("HTTP \(status) from \(endpoint.path): \(String(decoding: data, as: UTF8.self).prefix(200))")
        }
        return (data, http)
    }
}

/// Which Claude session each T3 thread runs, from T3's own database opened read-only.
enum T3SessionMap {
    private static let sessionColumn = "json_extract(p.payload_json, '$.nativeThreadRef.nativeId')"
    static let threadsQuery = """
        SELECT t.thread_id AS thread_id, \(sessionColumn) AS session_id
        FROM orchestration_v2_projection_threads t
        JOIN orchestration_v2_projection_provider_threads p ON p.provider_thread_id = t.active_provider_thread_id
        WHERE t.deleted_at IS NULL AND json_valid(p.payload_json)
        """

    static func sessionId(ofThread threadId: String, in database: URL = T3Home.stateDatabase) throws -> String? {
        try rows("\(threadsQuery) AND t.thread_id = ?", [threadId], in: database).first?.string("session_id")
    }

    /// The thread running `sessionId`, nil for a plain Claude Code session; throws when T3's database can't be read.
    static func threadId(ofSession sessionId: String, in database: URL = T3Home.stateDatabase) throws -> String? {
        try rows("\(threadsQuery) AND \(sessionColumn) = ?", [sessionId], in: database).first?.string("thread_id")
    }

    /// Which of `sessionIds` T3 runs, in one read, for lists of sessions.
    @concurrent static func t3Sessions(among sessionIds: [String], in database: URL = T3Home.stateDatabase) async -> Set<String> {
        let all = (try? rows(threadsQuery, [], in: database)) ?? []
        return Set(all.compactMap { $0.string("session_id") }).intersection(sessionIds)
    }

    /// No T3 database means no T3 threads; one that can't be read is an error, not an empty answer.
    private static func rows(_ sql: String, _ values: [String], in database: URL) throws -> [Row] {
        guard FileManager.default.fileExists(atPath: database.path) else { return [] }
        let db = try Database(path: database.path, busyTimeout: .seconds(1), readOnly: true)
        return try db.query(sql, values: values)
    }
}

/// Whether T3 Code can run agent work: its CLI, and its server, which every thread command needs.
struct T3HealthReport: Equatable, Sendable {
    var version: String?
    var versionError: String?
    var server: URL?
    var checkedAt = Date.now

    var isHealthy: Bool { version != nil && server != nil }
}

enum T3HealthCheck {
    /// "0.1.16" from "t3 v0.1.16".
    static func version(from output: String) -> String? {
        output.firstMatch(of: /v?(\d+\.\d+[\w.-]*)/).map { String($0.1) }
    }

    @concurrent static func run() async -> T3HealthReport {
        var report = T3HealthReport(server: try? T3Server.origin())
        do {
            report.version = version(from: try await T3Threads.t3(["--version"]))
            if report.version == nil { report.versionError = "unexpected output" }
        } catch {
            report.versionError = error.userMessage
        }
        return report
    }
}
