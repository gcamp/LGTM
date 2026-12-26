import Foundation

/// The app that runs a session's agent work: Claude Code's own `claude --bg` jobs, or T3 Code threads.
/// The setting picks it for new runs; a run or session stays with the app that owns it.
enum AgentApp: String, Codable, CaseIterable, Hashable, Sendable {
    case claude
    case t3

    var displayName: String {
        switch self {
        case .claude: "Claude"
        case .t3: "T3 Code"
        }
    }

    /// The button that opens a session in this app.
    var openTitle: String {
        switch self {
        case .claude: "Show in Claude App"
        case .t3: "Open in T3"
        }
    }

    var openHelp: String {
        switch self {
        case .claude: "Opens the session in the Claude desktop app"
        case .t3: "Opens the thread in T3 Code"
        }
    }

    /// The thread panel comes with T3; while new work goes to Claude, a session opens in its own app instead.
    var hasThreadPanel: Bool { self == .t3 && T3Home.isInstalled }

    /// What to do about a session waiting for input; `jobId` is a `claude --bg` job's short id.
    func answerHint(jobId: String) -> String {
        switch self {
        case .claude: "Run `claude attach \(jobId)` in a terminal to answer."
        case .t3: "Answer in its T3 thread."
        }
    }

    /// Starts a session in this app whose first turn is `message`, working in `worktree` of `clone`.
    func start(
        message: String, worktree: String, branch: String, clone: String, name: String, model: String?
    ) async throws -> BackgroundRun {
        switch self {
        case .claude:
            try await BackgroundSessions.start(
                message: message, worktree: worktree, branch: branch, clone: clone, name: name, model: model)
        case .t3:
            try await T3Threads.start(message: message, worktree: worktree, clone: clone, title: name, model: model)
        }
    }

    /// The app new runs start in.
    static var preferred: AgentApp {
        UserDefaults.standard.string(forKey: Preferences.agentAppKey).flatMap(AgentApp.init(rawValue:)) ?? .claude
    }
}

/// A record of agent work whose `app` is nil when it was saved before T3, all Claude.
protocol AgentOwned {
    var app: AgentApp? { get }
}

extension AgentOwned {
    var owner: AgentApp { app ?? .claude }
}

/// Opens a session in the app that owns it.
enum SessionOpener {
    /// `threadId` is set for a T3 run; otherwise a session that is a T3 thread still opens in T3.
    static func open(sessionId: String?, threadId: String? = nil) async throws {
        var thread = threadId
        if thread == nil, let sessionId { thread = try T3SessionMap.threadId(ofSession: sessionId) }
        if let thread {
            try await T3Threads.open(thread)
        } else if let sessionId {
            try await ClaudeAppLauncher.open(sessionId: sessionId)
        }
    }
}
