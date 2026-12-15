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

    /// What to do about a session waiting for input; `jobId` is a `claude --bg` job's short id.
    func answerHint(jobId: String) -> String {
        switch self {
        case .claude: "Run `claude attach \(jobId)` in a terminal to answer."
        case .t3: "Open in T3 to answer."
        }
    }

    /// The app new runs start in.
    static var preferred: AgentApp {
        UserDefaults.standard.string(forKey: Preferences.agentAppKey).flatMap(AgentApp.init(rawValue:)) ?? .claude
    }
}

/// Opens a session in the app that owns it.
enum SessionOpener {
    /// `threadId` is set for a T3 run; otherwise a session that is a T3 thread still opens in T3.
    static func open(sessionId: String?, threadId: String? = nil) async throws {
        let threadId = threadId ?? sessionId.flatMap { T3SessionMap.threadId(ofSession: $0) }
        if let threadId {
            try await T3Threads.open(threadId)
        } else if let sessionId {
            try await ClaudeAppLauncher.open(sessionId: sessionId)
        }
    }

    /// The app that owns `sessionId`: T3 Code when it is one of its threads.
    static func app(ofSession sessionId: String) -> AgentApp {
        T3SessionMap.threadId(ofSession: sessionId) == nil ? .claude : .t3
    }
}
