import AppKit
import CryptoKit
import Darwin
import Foundation
import LGTMCore
import Observation

/// LGTM's own MCP sign-in to T3, approved by the user on T3's consent page, which lets threads start in auto mode.
struct T3Connection: Codable, Equatable, Sendable {
    var token: String
    var expiresAt: Date
    var environmentId: String?

    /// A minute early, so a launch never presents a token that lapses mid-call.
    func isExpired(at now: Date = .now) -> Bool {
        now >= expiresAt.addingTimeInterval(-60)
    }
}

/// The token lives only in the Keychain item; its expiry and environment sit in UserDefaults too.
/// Reading the item can make macOS prompt, so status checks use those details alone.
struct T3ConnectionStore: Sendable {
    static let live = T3ConnectionStore(item: KeychainItem(service: "me.gcamp.lgtm.t3-mcp", account: "default"))
    let item: KeychainItem

    private struct Status: Codable {
        var expiresAt: Date
        var environmentId: String?
    }

    private var statusKey: String { "\(item.service).status" }

    /// When the stored connection expires, read without touching the Keychain; nil when there is none usable.
    func expiresAt(now: Date = .now, environmentId: String? = T3Home.environmentId()) -> Date? {
        guard let data = UserDefaults.standard.data(forKey: statusKey),
              let status = try? JSONDecoder().decode(Status.self, from: data)
        else { return nil }
        let connection = T3Connection(token: "", expiresAt: status.expiresAt, environmentId: status.environmentId)
        return Self.isUsable(connection, now: now, environmentId: environmentId) ? status.expiresAt : nil
    }

    /// Nil when there is none; skips the Keychain when the status says the connection is unusable.
    /// A connection saved before the status existed has none, so its item is read and the status backfilled.
    func load(now: Date = .now, environmentId: String? = T3Home.environmentId()) -> T3Connection? {
        let hasStatus = UserDefaults.standard.data(forKey: statusKey) != nil
        if hasStatus, expiresAt(now: now, environmentId: environmentId) == nil { return nil }
        guard let data = try? item.read(), let connection = try? JSONDecoder().decode(T3Connection.self, from: data),
              Self.isUsable(connection, now: now, environmentId: environmentId)
        else {
            delete()
            return nil
        }
        if !hasStatus { try? save(connection) }
        return connection
    }

    func save(_ connection: T3Connection) throws {
        try item.write(try JSONEncoder().encode(connection))
        let status = Status(expiresAt: connection.expiresAt, environmentId: connection.environmentId)
        UserDefaults.standard.set(try JSONEncoder().encode(status), forKey: statusKey)
    }

    func delete() {
        UserDefaults.standard.removeObject(forKey: statusKey)
        try? item.delete()
    }

    private static func isUsable(_ connection: T3Connection, now: Date, environmentId: String?) -> Bool {
        let otherEnvironment = connection.environmentId != nil && environmentId != nil && connection.environmentId != environmentId
        return !connection.isExpired(at: now) && !otherEnvironment
    }
}

enum T3OAuthError: LocalizedError, Equatable {
    case denied(String)
    case stateMismatch
    case noCode
    case readOnly
    case timedOut
    case cancelled
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case .denied(let reason): "T3 didn't approve LGTM (\(reason))."
        case .stateMismatch: "The approval came back for another sign-in. Connect again."
        case .noCode: "T3's answer carried no authorization code."
        case .readOnly: "T3 approved LGTM read-only, which can't start threads. Connect again and pick Auto."
        case .timedOut: "No approval came back from T3 in time."
        case .cancelled: "Connecting to T3 was cancelled."
        case .malformed(let detail): "T3 answered unexpectedly (\(detail))."
        }
    }
}

/// The pieces of T3's MCP OAuth flow: PKCE, a loopback redirect, and the authorize and token endpoints.
enum T3OAuth {
    static let callbackPath = "/lgtm/t3-callback"
    static let clientName = "LGTM"

    /// T3 matches loopback redirects ignoring the port (RFC 8252), so the listener's port can change every time.
    static func redirectURI(port: UInt16) -> String {
        "http://127.0.0.1:\(port)\(callbackPath)"
    }

    static func newVerifier() -> String {
        base64URL(Data((0..<48).map { _ in UInt8.random(in: 0...255) }))
    }

    static func codeChallenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func authorizeURL(origin: URL, clientId: String, redirectURI: String, challenge: String, state: String) -> URL? {
        var components = URLComponents(url: origin.appendingPathComponent("oauth/mcp/authorize"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI), URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "resource", value: origin.appendingPathComponent("mcp").absoluteString),
        ]
        return components?.url
    }

    /// The code T3 redirected back with, after checking it answers this sign-in.
    static func code(fromCallback url: URL, state: String) throws -> String {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let error = value("error", in: items) { throw T3OAuthError.denied(value("error_description", in: items) ?? error) }
        guard value("state", in: items) == state else { throw T3OAuthError.stateMismatch }
        guard let code = value("code", in: items), !code.isEmpty else { throw T3OAuthError.noCode }
        return code
    }

    private static func value(_ name: String, in items: [URLQueryItem]) -> String? {
        items.first { $0.name == name }?.value
    }

    /// The token endpoint's answer as a connection; a read-only grant can't start threads, so it is refused.
    static func connection(fromTokenResponse data: Data, now: Date = .now, environmentId: String?) throws -> T3Connection {
        struct TokenResponse: Decodable {
            var access_token: String
            var expires_in: Double
            var scope: String?
        }
        guard let response = try? JSONDecoder().decode(TokenResponse.self, from: data) else {
            throw T3OAuthError.malformed(String(decoding: data.prefix(200), as: UTF8.self))
        }
        guard response.scope?.split(separator: " ").contains("orchestration:operate") ?? true else { throw T3OAuthError.readOnly }
        return T3Connection(
            token: response.access_token, expiresAt: now.addingTimeInterval(response.expires_in), environmentId: environmentId)
    }

    /// Why a launch with the stored connection failed in a way that makes the connection useless, else nil.
    static func discardReason(for error: Error) -> String? {
        switch error as? T3Error {
        case .unauthorized?: "T3 no longer accepts LGTM's connection."
        case .tool(code: "runtime_mode_escalation_denied", _)?: "T3 approved LGTM below Auto access."
        default: nil
        }
    }
}

/// A one-shot HTTP listener on 127.0.0.1 for T3's redirect: it answers the browser and hands back the URL.
final class LoopbackReceiver: @unchecked Sendable {
    let port: UInt16
    private let descriptor: Int32
    private let lock = NSLock()
    private var cancelled = false

    init() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw T3OAuthError.malformed("socket: \(String(cString: strerror(errno)))") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                bind(listener, address, length) == 0 && listen(listener, 4) == 0 && getsockname(listener, address, &length) == 0
            }
        }
        guard bound else {
            Darwin.close(listener)
            throw T3OAuthError.malformed("listen: \(String(cString: strerror(errno)))")
        }
        descriptor = listener
        port = UInt16(bigEndian: address.sin_port)
    }

    deinit {
        Darwin.close(descriptor)
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }

    /// The first request for `path`, within `timeout`; anything else, like a favicon, gets a 404.
    func request(for path: String, timeout: Duration) async throws -> URL {
        let deadline = Date.now.addingTimeInterval(Double(timeout.components.seconds))
        return try await BlockingThread.run(throwing: { try self.accept(path: path, deadline: deadline) })
    }

    /// "/lgtm/t3-callback?code=…" from "GET /lgtm/t3-callback?code=… HTTP/1.1".
    static func requestTarget(_ head: String) -> String? {
        let parts = head.split(separator: "\r\n").first?.split(separator: " ") ?? []
        return parts.count >= 2 && parts[0] == "GET" ? String(parts[1]) : nil
    }

    private func accept(path: String, deadline: Date) throws -> URL {
        while true {
            if lock.withLock({ cancelled }) { throw T3OAuthError.cancelled }
            guard Date.now < deadline else { throw T3OAuthError.timedOut }
            var listening = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&listening, 1, 500) > 0 else { continue }
            let client = Darwin.accept(descriptor, nil, nil)
            guard client >= 0 else { continue }
            defer { Darwin.close(client) }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            guard let target = Self.requestTarget(readHead(client)), let url = URL(string: "http://127.0.0.1:\(port)\(target)"),
                  url.path == path
            else {
                respond(client, status: "404 Not Found", body: "Not found")
                continue
            }
            respond(client, status: "200 OK", body: "\(AppName.display) got T3's answer. You can close this tab.")
            return url
        }
    }

    private func readHead(_ client: Int32) -> String {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 65_536, !data.contains("\r\n\r\n".utf8) {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func respond(_ client: Int32, status: String, body: String) {
        let page = "<!doctype html><meta charset=utf-8><title>\(AppName.display)</title><p>\(body)</p>"
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\n"
            + "Connection: close\r\n\r\n\(page)"
        _ = response.withCString { write(client, $0, strlen($0)) }
    }
}

/// One "Connect to T3": registers LGTM as an MCP client, waits for the user's approval on T3's page, keeps the token.
final class T3OAuthFlow: Sendable {
    let consentURL: URL
    private let origin: URL
    private let receiver: LoopbackReceiver
    private let clientId: String
    private let redirectURI: String
    private let verifier: String
    private let state: String
    private let store: T3ConnectionStore

    private init(
        consentURL: URL, origin: URL, receiver: LoopbackReceiver, clientId: String, redirectURI: String, verifier: String,
        state: String, store: T3ConnectionStore
    ) {
        self.consentURL = consentURL
        self.origin = origin
        self.receiver = receiver
        self.clientId = clientId
        self.redirectURI = redirectURI
        self.verifier = verifier
        self.state = state
        self.store = store
    }

    /// Listens for the redirect and registers LGTM; the caller opens `consentURL` for the user to approve.
    static func begin(store: T3ConnectionStore = .live) async throws -> T3OAuthFlow {
        let origin = try T3Server.origin()
        let receiver = try LoopbackReceiver()
        let redirectURI = T3OAuth.redirectURI(port: receiver.port)
        let registration: [String: Any] = [
            "client_name": T3OAuth.clientName, "redirect_uris": [redirectURI], "token_endpoint_auth_method": "none",
        ]
        let data = try await post(origin.appendingPathComponent("oauth/mcp/register"), json: registration)
        guard let clientId = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["client_id"] as? String else {
            throw T3OAuthError.malformed("register: \(String(decoding: data.prefix(200), as: UTF8.self))")
        }
        let verifier = T3OAuth.newVerifier()
        let state = UUID().uuidString
        guard let url = T3OAuth.authorizeURL(
            origin: origin, clientId: clientId, redirectURI: redirectURI, challenge: T3OAuth.codeChallenge(for: verifier),
            state: state)
        else { throw T3OAuthError.malformed("authorize URL") }
        return T3OAuthFlow(
            consentURL: url, origin: origin, receiver: receiver, clientId: clientId, redirectURI: redirectURI,
            verifier: verifier, state: state, store: store)
    }

    /// Waits for the user's answer, trades the code for a token and keeps it in the Keychain.
    func finish(timeout: Duration = .seconds(900)) async throws -> T3Connection {
        let callback = try await receiver.request(for: T3OAuth.callbackPath, timeout: timeout)
        let code = try T3OAuth.code(fromCallback: callback, state: state)
        let form = [
            "grant_type": "authorization_code", "code": code, "redirect_uri": redirectURI, "client_id": clientId,
            "code_verifier": verifier, "resource": origin.appendingPathComponent("mcp").absoluteString,
        ]
        let data = try await Self.post(origin.appendingPathComponent("oauth/mcp/token"), form: form)
        let connection = try T3OAuth.connection(fromTokenResponse: data, environmentId: T3Home.environmentId())
        try store.save(connection)
        return connection
    }

    func cancel() {
        receiver.cancel()
    }

    /// Ends the token's session at T3; T3 answers 200 even for a token it no longer knows.
    static func revoke(_ token: String, origin: URL) async throws {
        _ = try await post(origin.appendingPathComponent("oauth/mcp/revoke"), form: ["token": token])
    }

    private static func post(_ url: URL, json: [String: Any]) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        return try await send(request)
    }

    private static func post(_ url: URL, form: [String: String]) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let pairs = form.sorted { $0.key < $1.key }.map { pair in
            "\(pair.key)=\(pair.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }
        request.httpBody = Data(pairs.joined(separator: "&").utf8)
        return try await send(request)
    }

    private static func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw T3OAuthError.malformed("HTTP \(status) from \(request.url?.path ?? ""): \(String(decoding: data.prefix(200), as: UTF8.self))")
        }
        return data
    }
}

/// Whether LGTM is connected to T3 for auto mode, for Settings and the banners of T3 runs.
@MainActor
@Observable
final class T3ConnectionModel {
    static let shared = T3ConnectionModel(store: .live)
    static let autoModeHint = "Reconnect to T3 for auto mode."

    private(set) var expiresAt: Date?
    private(set) var isWaitingForApproval = false
    private(set) var consentURL: URL?
    /// Why the last connect failed or the connection was dropped.
    private(set) var problem: String?
    @ObservationIgnored private let store: T3ConnectionStore
    @ObservationIgnored private var flow: T3OAuthFlow?

    init(store: T3ConnectionStore) {
        self.store = store
        expiresAt = store.expiresAt()
    }

    var isConnected: Bool { expiresAt.map { $0 > .now } ?? false }

    /// Opens T3's consent page; the user picks Auto and approves there.
    func connect() async {
        guard !isWaitingForApproval else { return }
        problem = nil
        isWaitingForApproval = true
        defer {
            isWaitingForApproval = false
            consentURL = nil
            flow = nil
        }
        do {
            let flow = try await T3OAuthFlow.begin(store: store)
            self.flow = flow
            consentURL = flow.consentURL
            NSWorkspace.shared.open(flow.consentURL)
            expiresAt = try await flow.finish().expiresAt
        } catch T3OAuthError.cancelled {
            return
        } catch {
            problem = error.userMessage
        }
    }

    func cancel() {
        flow?.cancel()
    }

    /// Revokes the token at T3 when it can, and forgets it either way.
    func disconnect() async {
        if let connection = store.load() {
            do {
                try await T3OAuthFlow.revoke(connection.token, origin: T3Server.origin())
                problem = nil
            } catch {
                problem = "Removed from \(AppName.display), but T3 couldn't revoke it: \(error.userMessage)"
            }
        }
        store.delete()
        expiresAt = nil
    }

    /// A launch found the stored connection unusable and deleted it.
    func lost(_ reason: String) {
        expiresAt = nil
        problem = "\(reason) \(Self.autoModeHint)"
    }
}
