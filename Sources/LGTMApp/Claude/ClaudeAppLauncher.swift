import Foundation

enum ClaudeAppLauncherError: LocalizedError {
    case invalidSessionId(String)

    var errorDescription: String? {
        switch self {
        case .invalidSessionId(let id): "\(id) isn't a Claude Code session id"
        }
    }
}

/// Opens Claude Code sessions in the Claude desktop app.
enum ClaudeAppLauncher {
    /// The link the desktop app imports a CLI session from; `claude --desktop` refuses to run with its output piped.
    static func resumeURL(sessionId: String) -> URL? {
        guard UUID(uuidString: sessionId) != nil else { return nil }
        var components = URLComponents()
        components.scheme = "claude"
        components.host = "resume"
        components.queryItems = [URLQueryItem(name: "session", value: sessionId.lowercased())]
        return components.url
    }

    static func open(sessionId: String) async throws {
        guard let url = resumeURL(sessionId: sessionId) else { throw ClaudeAppLauncherError.invalidSessionId(sessionId) }
        try await BackgroundSessions.stopJob(ofSession: sessionId)
        try await Shell.run(["open", url.absoluteString])
    }
}
