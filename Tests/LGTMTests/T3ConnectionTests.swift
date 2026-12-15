import Foundation
import Testing
@testable import LGTMApp

/// A Keychain item under a throwaway service, deleted after each test.
private struct TestKeychain {
    let item = KeychainItem(service: "me.gcamp.lgtm.tests.\(UUID().uuidString)", account: "default")
    var store: T3ConnectionStore { T3ConnectionStore(item: item) }
}

struct KeychainItemTests {
    @Test func writesReplacesAndDeletes() throws {
        let item = TestKeychain().item
        defer { try? item.delete() }
        #expect(try item.read() == nil)
        try item.write(Data("one".utf8))
        try item.write(Data("two".utf8))
        #expect(try item.read() == Data("two".utf8))
        try item.delete()
        #expect(try item.read() == nil)
        try item.delete()
    }
}

struct T3ConnectionStoreTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func keepsAConnectionUntilItExpires() throws {
        let keychain = TestKeychain()
        defer { keychain.store.delete() }
        let connection = T3Connection(token: "t", expiresAt: now.addingTimeInterval(3600), environmentId: "env")
        try keychain.store.save(connection)
        #expect(keychain.store.load(now: now, environmentId: "env") == connection)
        #expect(keychain.store.expiresAt(now: now, environmentId: "env") == connection.expiresAt)
        #expect(keychain.store.load(now: now.addingTimeInterval(3590), environmentId: "env") == nil)
        #expect(keychain.store.expiresAt(now: now.addingTimeInterval(3590), environmentId: "env") == nil)
    }

    @Test func ignoresAConnectionToAnotherEnvironment() throws {
        let keychain = TestKeychain()
        defer { keychain.store.delete() }
        try keychain.store.save(T3Connection(token: "t", expiresAt: now.addingTimeInterval(3600), environmentId: "env"))
        #expect(keychain.store.load(now: now, environmentId: "other") == nil)
        #expect(keychain.store.expiresAt(now: now, environmentId: "other") == nil)
    }

    @Test func readsTheStatusWithoutTheKeychain() throws {
        let keychain = TestKeychain()
        defer { keychain.store.delete() }
        let expiresAt = now.addingTimeInterval(3600)
        try keychain.store.save(T3Connection(token: "t", expiresAt: expiresAt, environmentId: "env"))
        try keychain.item.delete()
        #expect(keychain.store.expiresAt(now: now, environmentId: "env") == expiresAt)
    }

    @Test func backfillsTheStatusOfAConnectionSavedWithoutOne() throws {
        let keychain = TestKeychain()
        defer { keychain.store.delete() }
        let connection = T3Connection(token: "t", expiresAt: now.addingTimeInterval(3600), environmentId: "env")
        try keychain.item.write(try JSONEncoder().encode(connection))
        #expect(keychain.store.expiresAt(now: now, environmentId: "env") == nil)
        #expect(keychain.store.load(now: now, environmentId: "env") == connection)
        #expect(keychain.store.expiresAt(now: now, environmentId: "env") == connection.expiresAt)
    }

    @Test func neverReadsAnItemWhoseStatusIsUnusable() throws {
        let keychain = TestKeychain()
        defer { keychain.store.delete() }
        try keychain.store.save(T3Connection(token: "t", expiresAt: now.addingTimeInterval(3600), environmentId: "env"))
        #expect(keychain.store.load(now: now.addingTimeInterval(7200), environmentId: "env") == nil)
        #expect(try keychain.item.read() != nil)
    }

    @Test func deleteForgetsBoth() throws {
        let keychain = TestKeychain()
        try keychain.store.save(T3Connection(token: "t", expiresAt: now.addingTimeInterval(3600), environmentId: "env"))
        keychain.store.delete()
        #expect(keychain.store.expiresAt(now: now, environmentId: "env") == nil)
        #expect(try keychain.item.read() == nil)
    }
}

struct T3OAuthTests {
    @Test func derivesThePKCEChallenge() {
        // RFC 7636 appendix B.
        #expect(T3OAuth.codeChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(T3OAuth.newVerifier().count == 64)
    }

    @Test func buildsTheAuthorizeURL() throws {
        let url = try #require(T3OAuth.authorizeURL(
            origin: URL(string: "http://127.0.0.1:3773")!, clientId: "abc.def", redirectURI: T3OAuth.redirectURI(port: 5000),
            challenge: "c", state: "s"))
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
            .map { ($0.name, $0.value ?? "") })
        #expect(url.path == "/oauth/mcp/authorize")
        #expect(items["redirect_uri"] == "http://127.0.0.1:5000/lgtm/t3-callback")
        #expect(items["resource"] == "http://127.0.0.1:3773/mcp")
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["client_id"] == "abc.def")
    }

    @Test func readsTheCallback() throws {
        let ok = URL(string: "http://127.0.0.1:5000/lgtm/t3-callback?code=xyz&state=s&iss=http%3A%2F%2F127.0.0.1%3A3773")!
        #expect(try T3OAuth.code(fromCallback: ok, state: "s") == "xyz")
        #expect(throws: T3OAuthError.stateMismatch) { try T3OAuth.code(fromCallback: ok, state: "other") }
        let denied = URL(string: "http://127.0.0.1:5000/lgtm/t3-callback?error=access_denied&state=s")!
        #expect(throws: T3OAuthError.denied("access_denied")) { try T3OAuth.code(fromCallback: denied, state: "s") }
    }

    @Test func turnsTheTokenResponseIntoAConnection() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let granted = #"{"access_token":"tok","token_type":"Bearer","expires_in":2592000,"scope":"orchestration:read orchestration:operate"}"#
        let connection = try T3OAuth.connection(fromTokenResponse: Data(granted.utf8), now: now, environmentId: "env")
        #expect(connection == T3Connection(token: "tok", expiresAt: now.addingTimeInterval(2_592_000), environmentId: "env"))
        let readOnly = #"{"access_token":"tok","token_type":"Bearer","expires_in":60,"scope":"orchestration:read"}"#
        #expect(throws: T3OAuthError.readOnly) {
            try T3OAuth.connection(fromTokenResponse: Data(readOnly.utf8), now: now, environmentId: nil)
        }
    }

    @Test func dropsTheConnectionOnlyWhenT3RefusedIt() {
        #expect(T3OAuth.discardReason(for: T3Error.unauthorized) != nil)
        #expect(T3OAuth.discardReason(for: T3Error.tool(code: "runtime_mode_escalation_denied", message: "")) != nil)
        #expect(T3OAuth.discardReason(for: T3Error.serverNotRunning) == nil)
        #expect(T3OAuth.discardReason(for: T3Error.tool(code: "project_not_found", message: "")) == nil)
    }

    @Test func receivesTheRedirectOnLoopback() async throws {
        let receiver = try LoopbackReceiver()
        let url = URL(string: "http://127.0.0.1:\(receiver.port)/lgtm/t3-callback?code=xyz&state=s")!
        async let received = receiver.request(for: T3OAuth.callbackPath, timeout: .seconds(10))
        let (_, favicon) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(receiver.port)/favicon.ico")!)
        let (_, response) = try await URLSession.shared.data(from: url)
        #expect((favicon as? HTTPURLResponse)?.statusCode == 404)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(try await received == url)
        #expect(LoopbackReceiver.requestTarget("GET /a?b=c HTTP/1.1\r\nHost: x\r\n\r\n") == "/a?b=c")
    }
}
