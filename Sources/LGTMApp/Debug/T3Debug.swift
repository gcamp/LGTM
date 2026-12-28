import AppKit
import Foundation

/// `t3-connect` opens T3's consent page and waits (LGTM_DEBUG_WAIT, default 30 min) for the user to approve;
/// `t3-connection` prints whether LGTM is connected; `t3-disconnect` revokes the connection and deletes it;
/// `t3-origin` prints where T3's server is on this Mac and from the phone.
@MainActor
enum T3Debug {
    static func run(_ command: String) async -> Bool {
        switch command {
        case "t3-connect": await connect()
        case "t3-connection": printConnection()
        case "t3-disconnect":
            await T3ConnectionModel.shared.disconnect()
            print("disconnected; problem: \(T3ConnectionModel.shared.problem ?? "-")")
        case "t3-origin":
            print("mac: \((try? T3Server.origin())?.absoluteString ?? "-"), phone: \(await T3Server.tailnetOrigin()?.absoluteString ?? "-")")
        default: return false
        }
        return true
    }

    private static func connect() async {
        do {
            let flow = try await T3OAuthFlow.begin()
            print("consent page: \(flow.consentURL.absoluteString)")
            fflush(stdout)
            NSWorkspace.shared.open(flow.consentURL)
            let connection = try await flow.finish(timeout: .seconds(Int(DebugEnvironment.wait ?? 1800)))
            print("connected, expires \(connection.expiresAt.formatted(date: .abbreviated, time: .shortened))")
        } catch {
            print("error: \(error.userMessage)")
        }
    }

    private static func printConnection() {
        let connection = T3ConnectionStore.live.load()
        print("connected: \(connection != nil), expires: \(connection.map { "\($0.expiresAt)" } ?? "-")")
    }
}
