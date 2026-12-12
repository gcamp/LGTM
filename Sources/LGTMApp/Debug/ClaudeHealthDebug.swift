import AppKit
import SwiftUI

/// PRDESK_DEBUG=claude-health runs the read-only Claude Code check, prints it, and snapshots the Settings section with
/// this machine's result and a broken one, and a delivery banner carrying the warning.
@MainActor
enum ClaudeHealthDebug {
    static func run(hub: ReviewHub) async {
        let report = await ClaudeHealthCheck.run()
        print("claude: \(report.version ?? "not found (\(report.versionError ?? "-"))")")
        print("live delivery: \(report.live.summary)")
        print("background sessions: \(report.background.summary)")
        print("warning: \(report.warning ?? "none")")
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
            DeliveryBanner(model: model, phase: .live(name: "debug-session")) {}
                .environment(ClaudeHealthMonitor(report: broken))
        }
        let window = DebugCommands.offscreenWindow(view, size: NSSize(width: 560, height: 640))
        do {
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                window.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(800))
                try await DebugCommands.bitmap(of: window, webView: nil)?.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: "/tmp/prdesk-snapshot-claude-health-\(name).png"))
            }
            print("wrote /tmp/prdesk-snapshot-claude-health-{light,dark}.png")
        } catch {
            print("error: \(error)")
        }
    }
}
