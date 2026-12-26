import AppKit
import SwiftUI

/// `claude-health` prints the read-only Claude Code check and snapshots the Settings section with this machine's result
/// and a broken one, above a delivery banner carrying the warning.
@MainActor
enum ClaudeHealthDebug {
    static func run(hub: ReviewHub) async {
        let report = await ClaudeHealthCheck.run()
        print("claude: \(report.version ?? "not found (\(report.versionError ?? "-"))")")
        print("live delivery: \(report.live.summary)")
        print("background sessions: \(report.background.summary)")
        print("warning: \(report.warning ?? "none")")
        let t3 = await T3HealthCheck.run()
        print("t3: \(t3.version ?? "not found (\(t3.versionError ?? "-"))"), server: \(t3.server?.absoluteString ?? "not running")")
        let broken = ClaudeHealthReport(
            version: report.version ?? "9.9.9", live: .protocolChanged(found: 2, expected: 1),
            background: .failed("claude agents --json --all no longer prints a JSON list"))
        let model = hub.model(for: .trial("claude-health-debug"))
        let view = VStack(spacing: 0) {
            Form {
                ClaudeCodeSettingsSection(health: ClaudeHealthMonitor(report: report))
                ClaudeCodeSettingsSection(health: ClaudeHealthMonitor(report: broken))
            }
            .formStyle(.grouped)
            DeliveryBanner(model: model, phase: .live(name: "debug-session"), showThread: nil, showLog: {})
                .environment(ClaudeHealthMonitor(report: broken))
        }
        let window = DebugSnapshot.window(view, size: NSSize(width: 560, height: 640))
        do {
            try await DebugSnapshot.capture(window, name: "claude-health")
        } catch {
            print("error: \(error)")
        }
    }
}
