import Foundation

public enum RelayError: Error, Equatable, CustomStringConvertible {
    case status(Int, String)
    case badResponse

    public var description: String {
        switch self {
        case .status(let code, let body): body.isEmpty ? "The relay answered \(code)." : "The relay answered \(code): \(body)"
        case .badResponse: "The relay's answer couldn't be read."
        }
    }
}

/// A document as the relay lists it.
public struct RelayDocumentInfo: Codable, Hashable, Sendable {
    public var id: String
    public var hash: String
    public var size: Int
}

/// A queued action or a result as the relay stores it: the sender's id and the sealed bytes, in base64.
public struct RelayEnvelope: Codable, Hashable, Sendable {
    public var id: String
    public var body: String

    public var data: Data? { Data(base64Encoded: body) }
}

/// The relay's HTTP API for one channel; everything it sends and receives is already sealed.
public struct RelayClient: Sendable {
    public let base: URL
    public let channel: String
    private let session: URLSession

    public init(base: URL, channel: String, session: URLSession = .shared) {
        self.base = base
        self.channel = channel
        self.session = session
    }

    public func documents() async throws -> [RelayDocumentInfo] {
        try JSONDecoder().decode([RelayDocumentInfo].self, from: try await send(request("docs")))
    }

    /// The document's sealed bytes and hash; nil when it is missing, or unchanged from `knownHash`, which `wait` gives up to
    /// that many seconds to change.
    public func document(_ id: String, knownHash: String? = nil, wait: Int = 0) async throws -> (data: Data, hash: String)? {
        var request = request("docs/\(id)", waiting: wait)
        if let knownHash { request.setValue("\"\(knownHash)\"", forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RelayError.badResponse }
        switch http.statusCode {
        case 304, 404: return nil
        case 200..<300:
            let hash = http.value(forHTTPHeaderField: "X-LGTM-Hash") ?? ""
            return (data, hash)
        default: throw RelayError.status(http.statusCode, String(decoding: data.prefix(200), as: UTF8.self))
        }
    }

    public func putDocument(_ id: String, hash: String, sealed: Data) async throws {
        var request = request("docs/\(id)", method: "PUT")
        request.setValue(hash, forHTTPHeaderField: "X-LGTM-Hash")
        request.httpBody = sealed
        _ = try await send(request)
    }

    public func deleteDocument(_ id: String) async throws {
        _ = try await send(request("docs/\(id)", method: "DELETE"))
    }

    public func enqueue(_ id: String, sealed: Data) async throws {
        var request = request("actions/\(id)", method: "POST")
        request.httpBody = sealed
        _ = try await send(request)
    }

    /// Actions with no result yet; with `wait`, holds up to that many seconds for one to arrive.
    public func pendingActions(wait: Int = 0) async throws -> [RelayEnvelope] {
        var request = request("actions", query: [URLQueryItem(name: "wait", value: String(wait))])
        request.timeoutInterval = TimeInterval(wait + 30)
        return try JSONDecoder().decode([RelayEnvelope].self, from: try await send(request))
    }

    public func putResult(_ id: String, sealed: Data) async throws {
        var request = request("results/\(id)", method: "PUT")
        request.httpBody = sealed
        _ = try await send(request)
    }

    /// The answers there are; with `wait`, holds up to that many seconds for the first.
    public func results(_ ids: [String], wait: Int = 0) async throws -> [RelayEnvelope] {
        guard !ids.isEmpty else { return [] }
        let request = request("results", query: [URLQueryItem(name: "ids", value: ids.joined(separator: ","))], waiting: wait)
        return try JSONDecoder().decode([RelayEnvelope].self, from: try await send(request))
    }

    func request(_ path: String, method: String = "GET", query: [URLQueryItem] = [], waiting wait: Int = 0) -> URLRequest {
        var url = base.appending(path: "v1/\(channel)/\(path)")
        let query = wait > 0 ? query + [URLQueryItem(name: "wait", value: String(wait))] : query
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = wait > 0 ? TimeInterval(wait + 15) : 60
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RelayError.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw RelayError.status(http.statusCode, String(decoding: data.prefix(200), as: UTF8.self))
        }
        return data
    }
}

/// The relay as both sides use it: documents and actions sealed and opened with the pairing key on the way.
public struct SyncChannel: Sendable {
    public let pairing: Pairing
    public let client: RelayClient
    public let sealer: Sealer

    public init(pairing: Pairing, session: URLSession = .shared) {
        self.pairing = pairing
        client = RelayClient(base: pairing.relay, channel: pairing.key.channel, session: session)
        sealer = Sealer(key: pairing.key)
    }

    /// The plaintext and its hash, for comparing to what was uploaded before sealing anything.
    public func encode(_ value: some Encodable) throws -> (plaintext: Data, hash: String) {
        let plaintext = try SyncCoding.encoder.encode(value)
        return (plaintext, sealer.hash(plaintext))
    }

    public func putDocument(_ id: String, plaintext: Data, hash: String) async throws {
        try await client.putDocument(id, hash: hash, sealed: try sealer.seal(plaintext, as: .document(id)))
    }

    /// The document, or nil when it is missing or unchanged from `knownHash`.
    public func document<T: Decodable>(_ type: T.Type, id: String, knownHash: String? = nil) async throws -> (value: T, hash: String)? {
        guard let (sealed, hash) = try await client.document(id, knownHash: knownHash) else { return nil }
        return (try sealer.open(type, from: sealed, as: .document(id)), hash)
    }

    public func send(_ action: RemoteAction) async throws {
        let id = action.id.uuidString
        try await client.enqueue(id, sealed: try sealer.seal(action, as: .action(id)))
    }

    /// Pending actions, each opened or, when it isn't authentic, the error saying so.
    public func pendingActions(wait: Int = 0) async throws -> [(id: String, action: Result<RemoteAction, SealingError>)] {
        try await client.pendingActions(wait: wait).map { envelope in
            guard let sealed = envelope.data else { return (envelope.id, .failure(.malformed)) }
            do {
                let action = try sealer.open(RemoteAction.self, from: sealed, as: .action(envelope.id))
                return (envelope.id, action.id.uuidString == envelope.id ? .success(action) : .failure(.unauthentic))
            } catch let error as SealingError {
                return (envelope.id, .failure(error))
            } catch {
                return (envelope.id, .failure(.malformed))
            }
        }
    }

    public func post(_ result: RemoteActionResult) async throws {
        let id = result.id.uuidString
        try await client.putResult(id, sealed: try sealer.seal(result, as: .result(id)))
    }

    /// An action that isn't authentic still gets an answer, so it leaves the queue; nobody with the key will read it.
    public func reject(_ id: String) async throws {
        try await client.putResult(id, sealed: Data())
    }

    /// The results the relay has for these actions, holding up to `wait` seconds for the first; ones that don't open are left out.
    public func results(for ids: [UUID], wait: Int = 0) async throws -> [RemoteActionResult] {
        try await client.results(ids.map(\.uuidString), wait: wait).compactMap { envelope in
            guard let sealed = envelope.data,
                  let result = try? sealer.open(RemoteActionResult.self, from: sealed, as: .result(envelope.id)),
                  result.id.uuidString == envelope.id
            else { return nil }
            return result
        }
    }
}
