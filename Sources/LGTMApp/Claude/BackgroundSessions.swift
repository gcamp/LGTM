import Foundation
import Observation

/// What `claude agents --json` says about a background run.
enum BackgroundState: Hashable, Sendable {
    case working        // mid-turn
    case blocked        // waiting on a permission prompt or other input
    case idle           // turn finished, process still up
    case gone           // stopped or exited

    /// Mid-turn or waiting on input; the desktop app can't open the session until it settles.
    var isActive: Bool { self == .working || self == .blocked }
}

/// One entry of `claude agents --json --all`.
struct AgentEntry: Decodable, Hashable, Sendable {
    var pid: Int32?
    var id: String?
    var cwd: String?
    var kind: String?
    var sessionId: String?
    var name: String?
    var status: String?         // "busy" or "idle"
    var state: String?          // "working", "blocked", "done"…

    var backgroundState: BackgroundState {
        // A job stuck on a startup prompt (like approving a repo's MCP servers) has no process yet.
        if state == "blocked" { return .blocked }
        guard pid != nil else { return .gone }
        return status == "busy" ? .working : .idle
    }

    /// Whether this is a live `claude --bg` process running `sessionId`.
    func isRunningJob(of sessionId: String) -> Bool {
        self.sessionId == sessionId && kind == "background" && pid != nil
    }
}

enum BackgroundSessionError: LocalizedError {
    case noDirectory
    case noJobId(String)
    case notTrusted(String)

    var errorDescription: String? {
        switch self {
        case .noDirectory: "no checkout to start Claude in"
        case .notTrusted(let directory):
            "Claude Code doesn't trust \(directory) yet. Open a Claude session in \(directory) once to trust it."
        case .noJobId(let output): "claude --bg printed no session id (\(output.prefix(200)))"
        }
    }
}

/// Starts and inspects `claude --bg` sessions.
enum BackgroundSessions {
    /// Continues `sessionId` in the background with `message` as its next turn.
    static func resume(_ sessionId: String, message: String, in directory: String, isBackgroundJob: Bool) async throws -> BackgroundRun {
        // A background job keeps its own saved options; passing flags would start a copy instead of continuing it.
        let flags = isBackgroundJob ? [] : ["--permission-mode", "auto"]
        let output = try await Shell.run(
            ["claude", "--bg", "--resume", sessionId] + flags + [message], in: directory, environment: .withoutClaudeSession)
        let jobId = try jobId(in: output)
        let copied = output.contains("started a copy")
        return BackgroundRun(
            jobId: jobId, sessionId: copied ? await lookUpSessionId(ofJob: jobId) : sessionId, directory: directory, resumed: true)
    }

    /// Starts a new background session whose first turn is `message`, working in `worktree` of `clone`.
    /// It starts at the clone root because `claude --bg` refuses folders Claude Code hasn't trusted, like a new worktree.
    static func start(
        message: String, worktree: String, branch: String, clone: String, name: String, model: String? = nil
    ) async throws -> BackgroundRun {
        let modelFlags = model.map { ["--model", $0] } ?? []
        let text = confining(message, to: worktree, branch: branch, clone: clone)
        let output: String
        do {
            output = try await Shell.run(
                ["claude", "--bg", "--permission-mode", "auto", "--name", name] + modelFlags + [text], in: clone,
                environment: .withoutClaudeSession)
        } catch let failure as Shell.Failure where failure.message.contains("not trusted") {
            throw BackgroundSessionError.notTrusted(clone)
        }
        let jobId = try jobId(in: output)
        return BackgroundRun(jobId: jobId, sessionId: await lookUpSessionId(ofJob: jobId), directory: clone, resumed: false)
    }

    /// `message` led by the instruction to stay in `worktree`, unless that is the clone itself.
    static func confining(_ message: String, to worktree: String, branch: String, clone: String) -> String {
        guard FilePaths.canonical(worktree) != FilePaths.canonical(clone) else { return message }
        return "Work only in the worktree at \(worktree) (branch \(branch)); `cd` there before running any command and keep "
            + "all edits inside it.\n\n\(message)"
    }

    /// The id after "backgrounded · ", e.g. "backgrounded · 1b1e92f5".
    static func jobId(in output: String) throws -> String {
        guard let match = output.firstMatch(of: /backgrounded\s*·\s*([0-9A-Za-z_-]+)/) else {
            throw BackgroundSessionError.noJobId(output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return String(match.1)
    }

    static func agents() async -> [AgentEntry] {
        guard let json = try? await Shell.run(["claude", "agents", "--json", "--all"], environment: .withoutClaudeSession) else {
            return []
        }
        return (try? JSONDecoder().decode([AgentEntry].self, from: Data(json.utf8))) ?? []
    }

    /// Whether `sessionId` was itself started with `claude --bg`.
    static func isBackgroundJob(_ sessionId: String) async -> Bool {
        await agents().contains { $0.sessionId == sessionId && $0.kind == "background" }
    }

    /// Stops the running `claude --bg` job of `sessionId`, if any, and waits for it to exit.
    /// The desktop app refuses to open a session whose background job is still up.
    static func stopJob(ofSession sessionId: String) async throws {
        guard let jobId = await agents().first(where: { $0.isRunningJob(of: sessionId) })?.id else { return }
        try await Shell.run(["claude", "stop", jobId], environment: .withoutClaudeSession)
        for _ in 0..<20 {
            if !(await agents().contains { $0.isRunningJob(of: sessionId) }) { return }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// The registry lists a new job a moment after `--bg` returns.
    private static func lookUpSessionId(ofJob jobId: String) async -> String? {
        for _ in 0..<10 {
            if let sessionId = await agents().first(where: { $0.id == jobId })?.sessionId { return sessionId }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return nil
    }
}

/// Polls `claude agents --json`, and `t3 thread show` for T3 threads, for the background runs reviews are waiting on.
@MainActor
@Observable
final class BackgroundRunTracker {
    static let pollInterval: Duration = .seconds(4)
    /// A job can read idle for a moment before it picks up the message it was just given.
    static let startupGrace: TimeInterval = 10

    private struct Tracked {
        var since: Date
        var app: AgentApp
    }

    /// Latest state per job id (a T3 thread's id).
    private(set) var states: [String: BackgroundState] = [:]
    /// Why T3 couldn't be asked about a thread, while it can't, and after the run was given up as gone.
    private(set) var problems: [String: String] = [:]
    @ObservationIgnored private var tracked: [String: Tracked] = [:]
    @ObservationIgnored private var outages = T3Outages()
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    /// Starts following a job that was just given a message.
    func track(_ jobId: String, app: AgentApp = .claude) {
        tracked[jobId] = Tracked(since: .now, app: app)
        states[jobId] = .working
        startPolling()
    }

    /// Follows a job from an earlier send, e.g. after relaunching, without assuming it is busy.
    func watch(_ jobId: String, app: AgentApp = .claude) {
        guard tracked[jobId] == nil, states[jobId] == nil else { return }
        tracked[jobId] = Tracked(since: .distantPast, app: app)
        startPolling()
    }

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard let self, await self.poll() else { return }
            }
        }
    }

    /// Updates every tracked job; stops tracking those that settled, and the loop when none is left.
    private func poll() async -> Bool {
        let jobs = tracked
        let entries = jobs.values.contains { $0.app == .claude } ? await BackgroundSessions.agents() : []
        var polls: [String: T3ThreadPoll] = [:]
        for (jobId, job) in jobs where job.app == .t3 && outages.shouldPoll(jobId) {
            polls[jobId] = await T3Threads.state(of: jobId)
        }
        // Read `tracked` only after the last await; a job tracked again meanwhile waits for the next poll.
        for (jobId, job) in tracked where jobs[jobId]?.since == job.since {
            guard var state = settle(jobId, app: job.app, entries: entries, poll: polls[jobId]) else { continue }
            if state == .idle && Date.now.timeIntervalSince(job.since) < Self.startupGrace { state = .working }
            if states[jobId] != state { states[jobId] = state }
            if state == .idle || state == .gone { tracked[jobId] = nil }
        }
        guard !tracked.isEmpty else {
            pollTask = nil
            return false
        }
        return true
    }

    /// The job's state from this poll, or nil when there is nothing new, e.g. T3 is briefly unreachable.
    private func settle(_ jobId: String, app: AgentApp, entries: [AgentEntry], poll: T3ThreadPoll?) -> BackgroundState? {
        switch (app, poll) {
        case (.claude, _):
            return entries.first { $0.id == jobId }?.backgroundState ?? .gone
        case (.t3, .state(let state)?):
            outages.succeed(jobId)
            problems[jobId] = nil
            return state
        case (.t3, .unreachable(let reason)?):
            problems[jobId] = reason
            return outages.fail(jobId, interval: Double(Self.pollInterval.components.seconds)) ? .gone : nil
        case (.t3, nil):
            return nil
        }
    }
}

/// A readable log of a session from its transcript; `claude logs` prints raw terminal output.
enum SessionLog {
    struct Entry: Hashable, Identifiable {
        enum Role: Hashable { case user, assistant, tool }
        var id: Int
        var role: Role
        var text: String
    }

    static func entries(sessionId: String, limit: Int = 200) -> [Entry] {
        guard let transcript = SessionLocator.transcript(of: sessionId),
              let text = try? String(contentsOf: transcript, encoding: .utf8)
        else { return [] }
        var entries: [Entry] = []
        for line in text.split(whereSeparator: \.isNewline) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let message = object["message"] as? [String: Any]
            else { continue }
            append(message, type: object["type"] as? String, to: &entries)
        }
        return Array(entries.suffix(limit))
    }

    private static func append(_ message: [String: Any], type: String?, to entries: inout [Entry]) {
        let isAssistant = type == "assistant"
        if let text = message["content"] as? String {
            entries.append(Entry(id: entries.count, role: isAssistant ? .assistant : .user, text: text))
            return
        }
        for block in message["content"] as? [[String: Any]] ?? [] {
            switch block["type"] as? String {
            case "text":
                if let text = block["text"] as? String, !text.isEmpty {
                    entries.append(Entry(id: entries.count, role: isAssistant ? .assistant : .user, text: text))
                }
            case "tool_use":
                entries.append(Entry(id: entries.count, role: .tool, text: toolSummary(block)))
            default:
                break
            }
        }
    }

    private static func toolSummary(_ block: [String: Any]) -> String {
        let name = block["name"] as? String ?? "tool"
        let input = block["input"] as? [String: Any] ?? [:]
        let detail = input["command"] as? String ?? input["file_path"] as? String ?? input["description"] as? String ?? ""
        return detail.isEmpty ? name : "\(name): \(detail.prefix(300))"
    }
}
