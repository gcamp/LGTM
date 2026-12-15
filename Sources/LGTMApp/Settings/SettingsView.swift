import SwiftUI

struct SettingsView: View {
    @Environment(ClaudeHealthMonitor.self) private var health
    @AppStorage(Preferences.notificationsEnabledKey) private var notificationsEnabled = false
    @AppStorage(Preferences.pollIntervalKey) private var pollInterval = Preferences.defaultPollInterval
    @AppStorage(Preferences.inboxInBadgeKey) private var countsInboxInBadge = true
    @AppStorage(Preferences.showsInboxKey) private var showsInbox = true
    @AppStorage(Preferences.showsMenuBarKey) private var showsMenuBar = false
    @AppStorage(Preferences.dockModeKey) private var dockMode = DockMode.always
    @AppStorage(Preferences.badgesDockKey) private var badgesDock = true
    @State private var badgeBlocked = false
    @State private var launchAtLogin = LaunchAtLogin.isEnabled
    @State private var launchError: String?

    private static let intervals: [Double] = [60, 120, 300, 600, 900]

    var body: some View {
        Form {
            Section("GitHub") {
                Picker("Check for updates every", selection: $pollInterval) {
                    ForEach(Self.intervals, id: \.self) { seconds in
                        Text("\(Int(seconds) / 60) min").tag(seconds)
                    }
                }
                Toggle("Show GitHub inbox", isOn: $showsInbox)
                Toggle("Count GitHub notifications in the menu bar badge", isOn: $countsInboxInBadge)
                    .disabled(!showsInbox)
            }
            Section("Notifications") {
                Toggle("Show notifications", isOn: $notificationsEnabled)
                if !Notifier.isAvailable {
                    Text("Unavailable when not running as \(AppName.display).app.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(Notifier.Kind.allCases, id: \.self) { kind in
                    NotificationKindToggle(kind: kind)
                        .disabled(kind == .githubNotification && !showsInbox)
                }
                .disabled(!notificationsEnabled)
            }
            AgentAppSettingsSection()
            ClaudeCodeSettingsSection(health: health)
            Section("General") {
                Toggle("Show in menu bar", isOn: $showsMenuBar)
                Picker("Show in Dock", selection: $dockMode) {
                    Text("Always").tag(DockMode.always)
                    Text("Only while a window is open").tag(DockMode.whileWindowOpen)
                }
                .disabled(!showsMenuBar)
                if !showsMenuBar {
                    Text("Always, while the menu bar item is off, so \(AppName.display) stays reachable.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("Badge the Dock icon", isOn: $badgesDock)
                    .onChange(of: badgesDock) { refreshBadgePermission() }
                if badgesDock && badgeBlocked {
                    HStack {
                        Text("macOS is hiding the badge. Turn on Badges for \(AppName.display) in Notifications settings.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Open Settings", action: openNotificationSettings)
                            .controlSize(.small)
                    }
                }
                Toggle("Launch at login", isOn: $launchAtLogin)
                if let launchError {
                    Text(launchError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: refreshBadgePermission)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: notificationsEnabled) { _, enabled in
            if enabled { Task { await Notifier.requestAuthorization() } }
        }
        .onChange(of: showsMenuBar) { _, shown in
            if !shown { dockMode = .always }
        }
        .onChange(of: launchAtLogin) { _, enabled in
            updateLaunchAtLogin(enabled)
        }
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLogin.set(enabled)
            launchError = nil
        } catch {
            launchError = error.localizedDescription
        }
    }

    private func refreshBadgePermission() {
        Task {
            if badgesDock { await Notifier.requestAuthorization() }
            badgeBlocked = await Notifier.badgeAllowed() == false
        }
    }

    private func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }
}

private struct NotificationKindToggle: View {
    let kind: Notifier.Kind
    @AppStorage private var isOn: Bool

    init(kind: Notifier.Kind) {
        self.kind = kind
        _isOn = AppStorage(wrappedValue: kind.isOnByDefault, kind.preferenceKey)
    }

    var body: some View {
        Toggle(kind.label, isOn: $isOn)
            .padding(.leading, 16)
    }
}
