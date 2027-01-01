import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdTesting
import Testing
@testable import RelayCore

/// A clock tests move by hand.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date { lock.withLock { current } }

    func advance(days: Double) {
        lock.withLock { current = current.addingTimeInterval(days * 86400) }
    }
}

struct RelayStoreTests {
    static let channel = String(repeating: "ab", count: 16)
    let clock = TestClock()
    let store: RelayStore

    init() throws {
        let clock = clock
        store = try RelayStore(path: ":memory:", now: { clock.now })
    }

    @Test func documentsAreReplacedByIdAndListedWithTheirHash() async throws {
        try await store.putDocument(channel: Self.channel, id: "index", hash: "h1", body: [1, 2, 3])
        try await store.putDocument(channel: Self.channel, id: "index", hash: "h2", body: [4, 5])
        let listed = try await store.documents(channel: Self.channel)
        #expect(listed.map(\.id) == ["index"])
        #expect(listed.first?.hash == "h2")
        #expect(listed.first?.size == 2)
        #expect(try await store.document(channel: Self.channel, id: "index")?.body == [4, 5])
        #expect(try await store.documents(channel: String(repeating: "cd", count: 16)).isEmpty)
    }

    @Test func anActionQueuesOnceAndLeavesThePendingListWithItsResult() async throws {
        #expect(try await store.enqueue(channel: Self.channel, id: "a1", body: [1]))
        #expect(try await !store.enqueue(channel: Self.channel, id: "a1", body: [9]))
        try await store.enqueue(channel: Self.channel, id: "a2", body: [2])
        #expect(try await store.pending(channel: Self.channel).map(\.id) == ["a1", "a2"])
        #expect(try await store.pending(channel: Self.channel).first?.bytes == [1])
        try await store.putResult(channel: Self.channel, id: "a1", body: [7])
        #expect(try await store.pending(channel: Self.channel).map(\.id) == ["a2"])
        #expect(try await store.results(channel: Self.channel, ids: ["a1", "a2"]).map(\.id) == ["a1"])
    }

    @Test func aLongPollReturnsAsSoonAsAnActionArrives() async throws {
        let store = store
        let started = Date()
        async let waited = store.pending(channel: Self.channel, waiting: .seconds(30))
        try await Task.sleep(for: .milliseconds(200))
        try await store.enqueue(channel: Self.channel, id: "late", body: [1])
        #expect(try await waited.map(\.id) == ["late"])
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func aLongPollTimesOutEmpty() async throws {
        #expect(try await store.pending(channel: Self.channel, waiting: .milliseconds(100)).isEmpty)
    }

    @Test func aLongPollReturnsTheDocumentAsSoonAsItChanges() async throws {
        let store = store
        try await store.putDocument(channel: Self.channel, id: "index", hash: "h1", body: [1])
        let started = Date()
        async let waited = store.document(channel: Self.channel, id: "index", unless: "h1", waiting: .seconds(30))
        try await Task.sleep(for: .milliseconds(200))
        // Neither another document nor the same contents again is a change.
        try await store.putDocument(channel: Self.channel, id: "review", hash: "r1", body: [7])
        try await store.putDocument(channel: Self.channel, id: "index", hash: "h1", body: [1])
        try await Task.sleep(for: .milliseconds(200))
        try await store.putDocument(channel: Self.channel, id: "index", hash: "h2", body: [2])
        #expect(try await waited?.hash == "h2")
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func aDocumentThePhoneDoesNotHaveIsNotWaitedFor() async throws {
        let started = Date()
        #expect(try await store.document(channel: Self.channel, id: "index", unless: nil, waiting: .seconds(30)) == nil)
        try await store.putDocument(channel: Self.channel, id: "index", hash: "h1", body: [1])
        #expect(try await store.document(channel: Self.channel, id: "index", unless: nil, waiting: .seconds(30))?.hash == "h1")
        #expect(try await store.document(channel: Self.channel, id: "index", unless: "h0", waiting: .seconds(30))?.hash == "h1")
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(try await store.document(channel: Self.channel, id: "index", unless: "h1", waiting: .milliseconds(100))?.hash == "h1")
    }

    @Test func aLongPollReturnsAsSoonAsOneOfItsActionsIsAnswered() async throws {
        let store = store
        let started = Date()
        async let waited = store.results(channel: Self.channel, ids: ["a1", "a2"], waiting: .seconds(30))
        try await Task.sleep(for: .milliseconds(200))
        try await store.putResult(channel: Self.channel, id: "other", body: [1])
        try await store.putResult(channel: Self.channel, id: "a2", body: [2])
        #expect(try await waited.map(\.id) == ["a2"])
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func pruningDropsOldResultsTheirActionsAndStaleDocuments() async throws {
        try await store.putDocument(channel: Self.channel, id: "old", hash: "h", body: [1])
        try await store.enqueue(channel: Self.channel, id: "done", body: [1])
        try await store.putResult(channel: Self.channel, id: "done", body: [2])
        try await store.enqueue(channel: Self.channel, id: "never", body: [1])
        clock.advance(days: 15)
        try await store.putDocument(channel: Self.channel, id: "fresh", hash: "h", body: [1])
        try await store.prune(Retention())
        #expect(try await store.results(channel: Self.channel, ids: ["done"]).isEmpty)
        #expect(try await store.pending(channel: Self.channel).map(\.id) == ["never"])
        clock.advance(days: 16)
        try await store.prune(Retention())
        #expect(try await store.pending(channel: Self.channel).isEmpty)
        #expect(try await store.documents(channel: Self.channel).map(\.id) == ["fresh"])
    }
}

struct RelayRouterTests {
    static let channel = String(repeating: "0f", count: 16)
    static let base = "/v1/\(channel)"

    static func app() throws -> some ApplicationProtocol {
        Application(router: RelayRouter.build(store: try RelayStore(path: ":memory:")))
    }

    @Test func documentsRoundTripWithAnETag() async throws {
        try await Self.app().test(.router) { client in
            try await client.execute(
                uri: "\(Self.base)/docs/review.owner_repo_1", method: .put, headers: [RelayRouter.hashHeader: "abc123"],
                body: ByteBuffer(bytes: [1, 2, 3])
            ) { #expect($0.status == .noContent) }
            try await client.execute(uri: "\(Self.base)/docs/review.owner_repo_1", method: .get) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.eTag] == "\"abc123\"")
                #expect(Array(buffer: response.body) == [1, 2, 3])
            }
            try await client.execute(
                uri: "\(Self.base)/docs/review.owner_repo_1", method: .get, headers: [.ifNoneMatch: "\"abc123\""]
            ) { #expect($0.status == .notModified) }
            try await client.execute(
                uri: "\(Self.base)/docs/review.owner_repo_1?wait=1", method: .get, headers: [.ifNoneMatch: "\"abc123\""]
            ) { #expect($0.status == .notModified) }
            try await client.execute(
                uri: "\(Self.base)/docs/review.owner_repo_1?wait=30", method: .get, headers: [.ifNoneMatch: "\"old\""]
            ) { #expect($0.status == .ok) }
            try await client.execute(uri: "\(Self.base)/docs", method: .get) { response in
                let listed = try JSONDecoder.relay.decode([DocumentInfo].self, from: Data(buffer: response.body))
                #expect(listed.map(\.hash) == ["abc123"])
            }
            try await client.execute(uri: "\(Self.base)/docs/review.owner_repo_1", method: .delete) { #expect($0.status == .noContent) }
            try await client.execute(uri: "\(Self.base)/docs/review.owner_repo_1", method: .get) { #expect($0.status == .notFound) }
        }
    }

    @Test func anOpenLinkServesAPageOnThePhoneAndRedirectsToLoopbackOnTheMac() async throws {
        let phone: HTTPFields = [.userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) Safari/604.1"]
        let mac: HTTPFields = [.userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Safari/605.1.15"]
        try await Self.app().test(.router) { client in
            for link in ["trial/my%20repo-gcamp-fix", "pr/acme/infra/7"] {
                try await client.execute(uri: "/open/\(link)", method: .get, headers: mac) { response in
                    #expect(response.status == .found)
                    #expect(response.headers[.location] == "http://127.0.0.1:47817/\(link)")
                }
                try await client.execute(uri: "/open/\(link)", method: .get, headers: phone) { response in
                    #expect(response.status == .ok)
                    #expect(response.headers[.contentType] == "text/html; charset=utf-8")
                    #expect(String(buffer: response.body).contains("href=\"lgtm://\(link)\""))
                }
            }
        }
    }

    @Test func anOpenLinkRefusesWhatCouldLeaveThePage() {
        #expect(OpenLink(path: "/open/trial/a") != nil)
        for path in ["/open", "/open/", "/open//evil.example", "/open/trial/a\"onload=x", "/open/trial/<b>", "/open/trial/a'", "/v1/trial/a"] {
            #expect(OpenLink(path: path) == nil, "\(path)")
        }
    }

    @Test func aDocumentNeedsAHash() async throws {
        try await Self.app().test(.router) { client in
            try await client.execute(uri: "\(Self.base)/docs/index", method: .put, body: ByteBuffer(bytes: [1])) {
                #expect($0.status == .badRequest)
            }
        }
    }

    @Test func actionsQueueUntilAnswered() async throws {
        try await Self.app().test(.router) { client in
            try await client.execute(uri: "\(Self.base)/actions/A-1", method: .post, body: ByteBuffer(bytes: [5])) {
                #expect($0.status == .created)
            }
            try await client.execute(uri: "\(Self.base)/actions/A-1", method: .post, body: ByteBuffer(bytes: [5])) {
                #expect($0.status == .ok)
            }
            try await client.execute(uri: "\(Self.base)/actions?wait=0", method: .get) { response in
                let pending = try JSONDecoder.relay.decode([Envelope].self, from: Data(buffer: response.body))
                #expect(pending.map(\.id) == ["A-1"])
                #expect(pending.first?.bytes == [5])
            }
            try await client.execute(uri: "\(Self.base)/results/A-1", method: .put, body: ByteBuffer(bytes: [6])) {
                #expect($0.status == .noContent)
            }
            try await client.execute(uri: "\(Self.base)/actions", method: .get) { response in
                let pending = try JSONDecoder.relay.decode([Envelope].self, from: Data(buffer: response.body))
                #expect(pending.isEmpty)
            }
            try await client.execute(uri: "\(Self.base)/results?ids=A-1,B-2", method: .get) { response in
                let results = try JSONDecoder.relay.decode([Envelope].self, from: Data(buffer: response.body))
                #expect(results.map(\.id) == ["A-1"])
                #expect(results.first?.bytes == [6])
            }
        }
    }

    @Test func refusesChannelsAndIdsThatAreNotDerived() async throws {
        try await Self.app().test(.router) { client in
            try await client.execute(uri: "/v1/short/docs", method: .get) { #expect($0.status == .badRequest) }
            try await client.execute(uri: "/v1/\(String(repeating: "AB", count: 16))/docs", method: .get) {
                #expect($0.status == .badRequest)
            }
            try await client.execute(uri: "\(Self.base)/actions/a%20b", method: .post, body: ByteBuffer(bytes: [1])) {
                #expect($0.status == .badRequest)
            }
        }
    }
}

extension JSONDecoder {
    /// Hummingbird encodes dates as ISO 8601.
    static var relay: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
