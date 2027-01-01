import Foundation
import HTTPTypes
import Hummingbird

/// What the relay listens on and keeps; read from the environment by the executable.
public struct RelayConfiguration: Sendable {
    public var host = "0.0.0.0"
    public var port = 8787
    public var databasePath = "lgtm-relay.sqlite"
    public var retention = Retention()
    /// The largest document or action accepted; a review with a big diff runs to a few MB.
    public var maxBodySize = 32 * 1024 * 1024

    public init() {}

    public init(environment: [String: String]) {
        if let host = environment["LGTM_RELAY_HOST"] { self.host = host }
        if let port = environment["LGTM_RELAY_PORT"].flatMap(Int.init) { self.port = port }
        if let path = environment["LGTM_RELAY_DB"] { databasePath = path }
        if let days = environment["LGTM_RELAY_RESULT_DAYS"].flatMap(Int.init) { retention.results = .seconds(days * 86400) }
        if let days = environment["LGTM_RELAY_STALE_DAYS"].flatMap(Int.init) { retention.stale = .seconds(days * 86400) }
    }
}

extension Envelope: ResponseEncodable {}
extension DocumentInfo: ResponseEncodable {}

/// The relay's HTTP API. Every route but `open` is under a channel, an id the Mac and phone derive from their shared key.
///
/// - `GET /v1/:channel/docs` lists documents; `GET|PUT|DELETE /v1/:channel/docs/:id` reads, writes, removes one. A read
///   with `If-None-Match` and `?wait=s` long-polls for the document to change.
/// - `POST /v1/:channel/actions/:id` queues an action; `GET /v1/:channel/actions?wait=s` lists pending ones, long-polling.
/// - `PUT /v1/:channel/results/:id` answers an action; `GET /v1/:channel/results?ids=a,b&wait=s` reads answers,
///   long-polling for the first.
/// - `GET /open/<link>` opens `lgtm://<link>` on the phone and the Mac, for chat apps that only open web links.
public enum RelayRouter {
    static let hashHeader = HTTPField.Name("X-LGTM-Hash")!
    /// The longest a long poll holds the request open.
    static let maxWait = 60

    public static func build(store: RelayStore, maxBodySize: Int = RelayConfiguration().maxBodySize) -> Router<BasicRequestContext> {
        let router = Router()
        router.get("health") { _, _ in "ok" }
        router.get("open/**") { request, _ in
            guard let link = OpenLink(path: request.uri.path) else { throw HTTPError(.notFound) }
            return link.response(userAgent: request.headers[.userAgent] ?? "")
        }
        let channel = router.group("v1/:channel")
        channel.get("docs") { _, context in
            try await store.documents(channel: try channelId(context))
        }
        channel.get("docs/:id") { request, context in
            let known = request.headers[.ifNoneMatch]
            guard let document = try await store.document(
                channel: try channelId(context), id: try itemId(context), unless: known?.trimmingCharacters(in: ["\""]),
                waiting: wait(of: request))
            else { throw HTTPError(.notFound) }
            let etag = "\"\(document.hash)\""
            if known == etag { return Response(status: .notModified, headers: [.eTag: etag]) }
            return Response(
                status: .ok, headers: [.eTag: etag, .contentType: "application/octet-stream", hashHeader: document.hash],
                body: .init(byteBuffer: ByteBuffer(bytes: document.body)))
        }
        channel.put("docs/:id") { request, context in
            guard let hash = request.headers[hashHeader], isValidId(hash) else { throw HTTPError(.badRequest, message: "missing hash") }
            let body = try await bytes(of: request, limit: maxBodySize)
            try await store.putDocument(channel: try channelId(context), id: try itemId(context), hash: hash, body: body)
            return HTTPResponse.Status.noContent
        }
        channel.delete("docs/:id") { _, context in
            try await store.deleteDocument(channel: try channelId(context), id: try itemId(context))
            return HTTPResponse.Status.noContent
        }
        channel.post("actions/:id") { request, context in
            let body = try await bytes(of: request, limit: maxBodySize)
            let added = try await store.enqueue(channel: try channelId(context), id: try itemId(context), body: body)
            return added ? HTTPResponse.Status.created : HTTPResponse.Status.ok
        }
        channel.get("actions") { request, context in
            try await store.pending(channel: try channelId(context), waiting: wait(of: request))
        }
        channel.put("results/:id") { request, context in
            let body = try await bytes(of: request, limit: maxBodySize)
            try await store.putResult(channel: try channelId(context), id: try itemId(context), body: body)
            return HTTPResponse.Status.noContent
        }
        channel.get("results") { request, context in
            let ids = (request.uri.queryParameters.get("ids") ?? "").split(separator: ",").map(String.init).filter(isValidId)
            return try await store.results(channel: try channelId(context), ids: Array(ids.prefix(200)), waiting: wait(of: request))
        }
        return router
    }

    private static func wait(of request: Request) -> Duration {
        .seconds(min(max(request.uri.queryParameters.get("wait", as: Int.self) ?? 0, 0), maxWait))
    }

    /// Hex, 32 to 64 characters: the channel is derived from the key, never chosen by hand.
    static func channelId(_ context: BasicRequestContext) throws -> String {
        guard let channel = context.parameters.get("channel"), (32...64).contains(channel.count),
              channel.allSatisfy(\.isHexDigit), channel == channel.lowercased()
        else { throw HTTPError(.badRequest, message: "bad channel") }
        return channel
    }

    static func itemId(_ context: BasicRequestContext) throws -> String {
        guard let id = context.parameters.get("id"), isValidId(id) else { throw HTTPError(.badRequest, message: "bad id") }
        return id
    }

    /// Letters, digits, `.`, `_` and `-`, at most 200: review keys, UUIDs and hashes.
    static func isValidId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 200
            && id.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    private static func bytes(of request: Request, limit: Int) async throws -> [UInt8] {
        var buffer = try await request.body.collect(upTo: limit)
        return buffer.readBytes(length: buffer.readableBytes) ?? []
    }
}

/// The relay as a Hummingbird application, pruning on a timer while it runs.
public enum Relay {
    public static func application(_ configuration: RelayConfiguration) throws -> some ApplicationProtocol {
        let store = try RelayStore(path: configuration.databasePath)
        let retention = configuration.retention
        Task {
            while !Task.isCancelled {
                do { try await store.prune(retention) } catch { print("lgtm-relay: prune failed: \(error)") }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
        return Application(
            router: RelayRouter.build(store: store, maxBodySize: configuration.maxBodySize),
            configuration: .init(address: .hostname(configuration.host, port: configuration.port), serverName: "lgtm-relay"))
    }
}
