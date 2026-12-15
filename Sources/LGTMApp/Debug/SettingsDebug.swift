import AppKit
import SwiftUI

/// `snapshot:settings` renders each pane of the real Settings window, moved offscreen, then the Agents pane with T3
/// Code picked against a stand-in connection, so neither reads the Keychain.
@MainActor
enum SettingsDebug {
    private static let defaultsSuite = "me.gcamp.lgtm.debug-settings"

    static func run(_ command: String) async -> Bool {
        guard command == "snapshot:settings" else { return false }
        do {
            try await snapshotWindow()
            try await snapshotT3()
        } catch {
            print("error: \(error)")
        }
        return true
    }

    private static func snapshotWindow() async throws {
        _ = DebugSnapshot.window(SettingsOpener(), size: NSSize(width: 10, height: 10))
        try await DebugSnapshot.wait(seconds: 5) { settingsWindow() != nil }
        guard let window = settingsWindow(), let items = window.toolbar?.items else {
            throw DebugError.failed("the Settings window didn't open")
        }
        window.setFrameOrigin(NSPoint(x: -4000, y: 0))
        for (pane, item) in zip(SettingsPane.allCases, items) {
            if let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
            try await Task.sleep(for: .seconds(1))
            try await capture(window, name: "settings-\(pane.rawValue)")
            print("\(pane.title): \(Int(window.frame.width))×\(Int(window.frame.height))")
        }
    }

    private static func snapshotT3() async throws {
        guard let defaults = UserDefaults(suiteName: defaultsSuite) else { return }
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }
        defaults.set(AgentApp.t3.rawValue, forKey: Preferences.agentAppKey)
        let report = T3HealthReport(version: "0.1.16", server: URL(string: "http://127.0.0.1:3773"))
        let connection = T3ConnectionModel(store: T3ConnectionStore(item: KeychainItem(service: defaultsSuite, account: "none")))
        let health = ClaudeHealthMonitor(report: await ClaudeHealthCheck.run())
        let pane = AgentSettingsPane(t3Report: report, t3Connection: connection)
            .environment(health)
            .defaultAppStorage(defaults)
        let window = DebugSnapshot.window(pane, size: NSSize(width: 480, height: 400))
        window.styleMask.remove(.fullSizeContentView)
        window.title = "Agents"
        try await Task.sleep(for: .milliseconds(300))
        window.setContentSize(window.contentView?.fittingSize ?? window.frame.size)
        try await DebugSnapshot.capture(window, name: "settings-agents-t3")
    }

    /// The Settings window follows the app's appearance rather than its own.
    private static func capture(_ window: NSWindow, name: String) async throws {
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(800))
            let path = DebugSnapshot.path("\(name)-\(appearanceName)")
            try DebugSnapshot.write(try await DebugSnapshot.bitmap(of: window, webView: nil), to: path)
        }
        NSApp.appearance = nil
        print("wrote \(DebugSnapshot.path("\(name)-{light,dark}"))")
    }

    private static func settingsWindow() -> NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true && $0.isVisible }
    }
}

private struct SettingsOpener: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Color.clear.onAppear { openSettings() }
    }
}
