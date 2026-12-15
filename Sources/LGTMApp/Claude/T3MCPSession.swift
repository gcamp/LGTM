import Foundation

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
