import Foundation
import Testing
@testable import LGTMApp

struct ClaudeHealthTests {
    private static let valid = """
        {"pid":72405,"sessionId":"6a21588e","cwd":"/Users/me/Dev/app","version":"2.1.345","peerProtocol":1,
         "kind":"interactive","entrypoint":"claude-desktop","messagingSocketPath":"/tmp/cc-socks/72405.sock","status":"idle"}
        """

    private func entry(_ json: String) -> Data { Data(json.utf8) }

    @Test func acceptsTheRegistryAsItIs() {
        #expect(ClaudeHealthCheck.missingFields(in: entry(Self.valid)).isEmpty)
        #expect(ClaudeHealthCheck.liveDelivery([entry(Self.valid)], keyedPids: [72405]) == .ok(protocolVersion: 1, sessions: 1))
        #expect(ClaudeHealthCheck.liveDelivery([], keyedPids: []) == .noSessions)
        #expect(LiveDeliveryHealth.ok(protocolVersion: 1, sessions: 2).summary == "OK — protocol 1, 2 live sessions")
    }

    @Test func reportsMissingOrRetypedFields() {
        let noSocket = Self.valid.replacingOccurrences(of: #""messagingSocketPath":"/tmp/cc-socks/72405.sock","#, with: "")
        let stringPid = Self.valid.replacingOccurrences(of: #""pid":72405"#, with: #""pid":"72405""#)
        #expect(ClaudeHealthCheck.missingFields(in: entry(noSocket)) == ["messagingSocketPath"])
        #expect(ClaudeHealthCheck.missingFields(in: entry(stringPid)) == ["pid"])
        #expect(ClaudeHealthCheck.missingFields(in: entry("[1]")) == ["a JSON object"])
        let health = ClaudeHealthCheck.liveDelivery([entry(Self.valid), entry(noSocket), entry(noSocket)], keyedPids: [72405])
        #expect(health == .formatChanged(missing: ["messagingSocketPath"]))
        #expect(!health.isHealthy)
    }

    @Test func reportsAProtocolChange() {
        let next = Self.valid.replacingOccurrences(of: #""peerProtocol":1"#, with: #""peerProtocol":2"#)
        let health = ClaudeHealthCheck.liveDelivery([entry(Self.valid), entry(next)], keyedPids: [72405])
        #expect(health == .protocolChanged(found: 2, expected: 1))
        #expect(health.summary.hasPrefix("Protocol changed (found 2, expected 1)"))
        let report = ClaudeHealthReport(version: "2.2.0", live: health, background: .ok(sessions: 0))
        #expect(!report.isHealthy && report.warning?.contains("Claude Code 2.2.0") == true)
    }

    @Test func needsAMessagingKey() {
        #expect(ClaudeHealthCheck.liveDelivery([entry(Self.valid)], keyedPids: []) == .noMessagingKeys)
    }

    @Test func parsesAgentsAndVersion() {
        let agents = #"[{"pid":72405,"cwd":"/x","kind":"interactive","sessionId":"6a21588e","status":"idle"}]"#
        #expect(ClaudeHealthCheck.backgroundSessions(agents) == .ok(sessions: 1))
        #expect(ClaudeHealthCheck.backgroundSessions("[]") == .ok(sessions: 0))
        #expect(!ClaudeHealthCheck.backgroundSessions(#"{"agents":[]}"#).isHealthy)
        #expect(!ClaudeHealthCheck.backgroundSessions(#"[{"pid":1,"id":"a"}]"#).isHealthy)
        #expect(ClaudeHealthCheck.version(from: "2.1.346 (Claude Code)\n") == "2.1.346")
        #expect(ClaudeHealthCheck.version(from: "error: unknown") == nil)
        let healthy = ClaudeHealthReport(version: "2.1.346", live: .noSessions, background: .ok(sessions: 0))
        #expect(healthy.isHealthy && healthy.warning == nil)
        #expect(ClaudeHealthReport(version: nil, live: .noSessions, background: .ok(sessions: 0)).warning != nil)
    }
}
