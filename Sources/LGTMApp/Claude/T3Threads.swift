import Darwin
import Foundation
import LGTMCore
import LGTMSync

/// Where T3 Code keeps its state: `$T3CODE_HOME` or ~/.t3, the server's own files under userdata.
enum T3Home {
    static var base: URL {
        ProcessInfo.processInfo.environment["T3CODE_HOME"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".t3")
    }

    static var userdata: URL { base.appendingPathComponent("userdata") }
    static var stateDatabase: URL { userdata.appendingPathComponent("statev2.sqlite") }
    static var serverRuntime: URL { userdata.appendingPathComponent("server-runtime.json") }

    /// Whether T3 Code has run on this Mac.
    static let isInstalled = environmentId() != nil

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

    // MARK: - Signing in

    /// A one-time link that signs a web view in to the server, as `t3 pair` does for a browser. `origin` is where the web
    /// view reaches it.
    static func pairingLink(to origin: URL, label: String) async throws -> URL {
        let output = try await T3Threads.t3(pairingArguments(origin: origin, label: label))
        guard let link = pairingLink(in: output, origin: origin) else { throw T3Error.unexpected("no pairing link") }
        return link
    }

    static func pairingArguments(origin: URL, label: String) -> [String] {
        ["auth", "pairing", "create", "--ttl", "5m", "--label", label, "--base-url", origin.absoluteString]
            + T3Page.scopes.flatMap { ["--scope", $0] }
    }

    /// The link `t3 auth pairing create` prints, only when it is for `origin`.
    static func pairingLink(in output: String, origin: URL) -> URL? {
        output.split(whereSeparator: \.isWhitespace).lazy.compactMap { URL(string: String($0)) }
            .first { T3Page.isPairingLink($0, of: origin) }
    }

    // MARK: - From the phone

    /// Where the phone reaches the running server: the HTTPS address Tailscale Serve gives it, nil when it gives none.
    static func tailnetOrigin() async -> URL? {
        guard let origin = try? origin() else { return nil }
        for tailscale in ["tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"] {
            // Without the variable, the app's binary may open the app instead of answering.
            let command = ["TAILSCALE_BE_CLI=1", tailscale, "serve", "status", "--json"]
            guard let output = try? await Shell.run(command, timeout: .seconds(5)) else { continue }
            return tailnetOrigin(serving: origin, inServeStatus: output)
        }
        return nil
    }

    private struct ServeStatus: Decodable {
        struct Site: Decodable {
            struct Handler: Decodable {
                var proxy: String?
                enum CodingKeys: String, CodingKey { case proxy = "Proxy" }
            }
            var handlers: [String: Handler]?
            enum CodingKeys: String, CodingKey { case handlers = "Handlers" }
        }
        struct Port: Decodable {
            var https: Bool?
            enum CodingKeys: String, CodingKey { case https = "HTTPS" }
        }
        var sites: [String: Site]?
        var ports: [String: Port]?
        enum CodingKeys: String, CodingKey { case sites = "Web", ports = "TCP" }
    }

    /// The HTTPS site whose root `tailscale serve status --json` says goes to `origin`. T3's page needs the root.
    static func tailnetOrigin(serving origin: URL, inServeStatus output: String) -> URL? {
        guard let status = try? JSONDecoder().decode(ServeStatus.self, from: Data(output.utf8)) else { return nil }
        for (site, served) in (status.sites ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let proxy = served.handlers?["/"]?.proxy.flatMap(URL.init(string:)), proxy.port == origin.port,
                  ["127.0.0.1", "localhost"].contains(proxy.host()),
                  let port = site.split(separator: ":").last.map(String.init), status.ports?[port]?.https == true
            else { continue }
            return URL(string: "https://" + (port == "443" ? String(site.dropLast(4)) : site))
        }
        return nil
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

/// Starts, follows, messages and opens T3 Code threads.
enum T3Threads {
    static let provider = "claudeAgent"
    /// LGTM's model names to T3's Claude slugs; a full slug passes through.
    static let modelSlugs = [
        "opus": "claude-opus-5-6", "sonnet": "claude-sonnet-5-6", "fable": "claude-fable-5-2", "haiku": "claude-haiku-5-5",
    ]

    /// Nil without a model LGTM knows, which leaves the choice to T3's own default model and effort.
    static func modelSelection(for model: String?) -> [String: String]? {
        guard let model = model?.lowercased(), let slug = model.hasPrefix("claude-") ? model : modelSlugs[model] else { return nil }
        return ["instanceId": provider, "model": slug]
    }

    static func state(status: String, pendingRequests: Int) -> BackgroundState {
        switch status {
        case "preparing", "queued", "starting", "running": pendingRequests > 0 ? .blocked : .working
        case "waiting": .blocked
        case "completed", "idle": .idle
        default: .gone
        }
    }

    /// The thread on this Mac's T3; nil before T3 has run here.
    static func thread(_ threadId: String, environmentId: String? = T3Home.environmentId()) -> T3Thread? {
        environmentId.map { T3Thread(environmentId: $0, threadId: threadId) }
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
        guard let url = thread(threadId)?.macURL else {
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
        ]
        arguments["modelSelection"] = modelSelection(for: launch.model)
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
