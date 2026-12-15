import CryptoKit
import Darwin
import Foundation

/// A running Claude Code session, from its ~/.claude/sessions/<pid>.json registry entry.
struct LiveSession: Decodable, Hashable, Sendable {
    var pid: Int32
    var sessionId: String
    var cwd: String
    var kind: String?
    var entrypoint: String?         // "claude-desktop", "sdk-cli" or "cli"
    var status: String?             // "idle" or "busy"
    var peerProtocol: Int?
    var messagingSocketPath: String?
    var name: String?
    var updatedAt: Double?
    var jobId: String?              // set for `claude --bg` sessions

    var displayName: String { name ?? String(sessionId.prefix(8)) }

    /// The entrypoint of the Claude processes T3 Code runs; they take messages through T3, not this socket.
    static let t3Entrypoint = "t3-code"
}

enum LiveSessionError: LocalizedError {
    case noLiveSession
    case unsupportedProtocol(Int?)
    case noToken
    case socket(String)
    case runByT3

    var errorDescription: String? {
        switch self {
        case .runByT3: "T3 Code runs the session, and LGTM couldn't find its thread"
        case .noLiveSession: "no live session"
        case .unsupportedProtocol(let version): "the session speaks peer protocol \(version.map(String.init) ?? "none")"
        case .noToken: "no messaging key for the session"
        case .socket(let detail): "couldn't reach the session (\(detail))"
        }
    }
}

/// Reads the registry Claude Code keeps of its running sessions. The format is undocumented, so every field is optional-tolerant.
enum LiveSessionRegistry {
    static let directory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/sessions")
    static let supportedProtocol = 1

    /// Entries whose process is still running.
    static func sessions() -> [LiveSession] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var sessions: [LiveSession] = []
        for file in files where file.pathExtension == "json" && Int32(file.deletingPathExtension().lastPathComponent) != nil {
            guard let data = try? Data(contentsOf: file),
                  let session = try? JSONDecoder().decode(LiveSession.self, from: data),
                  isRunning(session.pid)
            else { continue }
            sessions.append(session)
        }
        return sessions
    }

    /// The session with the context's id, else the only session working in the branch's own worktree.
    static func session(for context: ReviewContext, among running: [LiveSession]? = nil) -> LiveSession? {
        let sessions = running ?? sessions()
        if let sessionId = context.sessionId, let match = sessions.first(where: { $0.sessionId == sessionId }) {
            return match
        }
        // A session in the main checkout could be on any branch, so only a worktree says it works on this one.
        guard let directory = context.workingDirectory.map(FilePaths.canonical),
              directory != context.repoPath.map(FilePaths.canonical)
        else { return nil }
        // An ambiguous match could hand the review to an unrelated session in the same checkout.
        let matches = sessions.filter { FilePaths.canonical($0.cwd) == directory }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Like `session(for:)`, but fails with the reason live delivery isn't possible.
    static func deliverableSession(for context: ReviewContext) throws -> LiveSession {
        guard let session = session(for: context) else { throw LiveSessionError.noLiveSession }
        try checkDeliverable(session)
        return session
    }

    /// A T3 session takes messages only through T3, so its socket is off limits.
    static func checkDeliverable(_ session: LiveSession) throws {
        guard session.entrypoint != LiveSession.t3Entrypoint else { throw LiveSessionError.runByT3 }
        guard session.peerProtocol == supportedProtocol else { throw LiveSessionError.unsupportedProtocol(session.peerProtocol) }
    }

    /// The token from `<pid>.<sha256-hex(socket path)>.key`, the file Claude Code writes beside the registry entry.
    static func peerToken(for session: LiveSession, socketPath: String) -> String? {
        let digest = SHA256.hash(data: Data(socketPath.utf8)).map { String(format: "%02x", $0) }.joined()
        var candidates = [directory.appendingPathComponent("\(session.pid).\(digest).key")]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        candidates += files.filter { $0.pathExtension == "key" && $0.lastPathComponent.hasPrefix("\(session.pid).") }
        for file in candidates {
            guard let data = try? Data(contentsOf: file),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = object["peerToken"] as? String
            else { continue }
            return token
        }
        return nil
    }

    static func isRunning(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }
}

/// Sends a user message into a live session over its messaging socket (NDJSON: auth, then the message).
enum PeerMessenger {
    private struct Auth: Encodable {
        var type = "auth"
        var token: String
    }

    private struct UserMessage: Encodable {
        struct Content: Encodable {
            var role = "user"
            var content: String
        }
        var type = "user"
        var sessionId: String
        var priority = "next"
        var from = "lgtm"
        var message: Content

        enum CodingKeys: String, CodingKey {
            case type, sessionId = "session_id", priority, from, message
        }
    }

    /// The session acknowledges nothing, so success means the bytes reached its socket.
    static func send(_ text: String, to session: LiveSession) async throws {
        guard let socketPath = session.messagingSocketPath else { throw LiveSessionError.socket("no socket path") }
        guard let token = LiveSessionRegistry.peerToken(for: session, socketPath: socketPath) else { throw LiveSessionError.noToken }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var payload = try encoder.encode(Auth(token: token))
        payload.append(UInt8(ascii: "\n"))
        payload.append(try encoder.encode(UserMessage(sessionId: session.sessionId, message: .init(content: text))))
        payload.append(UInt8(ascii: "\n"))
        let data = payload
        try await Task.detached { try write(data, toSocketAt: socketPath) }.value
    }

    private static func write(_ data: Data, toSocketAt path: String) throws {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw LiveSessionError.socket(lastError("socket")) }
        defer { close(descriptor) }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else { throw LiveSessionError.socket("socket path too long") }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
            buffer[pathBytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw LiveSessionError.socket(lastError("connect")) }

        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw LiveSessionError.socket(lastError("write"))
                }
                offset += written
            }
        }
        shutdown(descriptor, SHUT_WR)
    }

    private static func lastError(_ call: String) -> String {
        "\(call): \(String(cString: strerror(errno)))"
    }
}
