import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @AppStorage(Preferences.notificationsEnabledKey) private var notificationsEnabled = false
    @AppStorage(Preferences.pollIntervalKey) private var pollInterval = Preferences.defaultPollInterval
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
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
                }
                .disabled(!notificationsEnabled)
            }
            Section("General") {
                Toggle("Launch at login", isOn: $launchAtLogin)
                if let launchError {
                    Text(launchError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: notificationsEnabled) { _, enabled in
            if enabled { Task { await Notifier.requestAuthorization() } }
        }
        .onChange(of: launchAtLogin) { _, enabled in
            updateLaunchAtLogin(enabled)
        }
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchError = nil
        } catch {
            launchError = error.localizedDescription
        }
    }
}

private struct NotificationKindToggle: View {
    let kind: Notifier.Kind
    @AppStorage private var isOn: Bool

    init(kind: Notifier.Kind) {
        self.kind = kind
        _isOn = AppStorage(wrappedValue: true, kind.preferenceKey)
    }

    var body: some View {
        Toggle(kind.label, isOn: $isOn)
            .padding(.leading, 16)
    }
}
