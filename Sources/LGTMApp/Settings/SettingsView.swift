import SwiftUI

/// The Settings window: a toolbar of panes, the window sized to the one showing.
struct SettingsView: View {
    var body: some View {
        TabView {
            ForEach(SettingsPane.allCases, id: \.self) { pane in
                Tab {
                    SettingsPaneView(pane: pane)
                } label: {
                    Label { Text(pane.title) } icon: { pane.icon }
                }
            }
        }
    }
}

enum SettingsPane: String, CaseIterable {
    case general, badge, github, notifications, agents, phone

    var title: String {
        switch self {
        case .general: "General"
        case .badge: "Badge"
        case .github: "GitHub"
        case .notifications: "Notifications"
        case .agents: "Agents"
        case .phone: "iPhone"
        }
    }

    var icon: Image {
        switch self {
        case .general: Image(systemName: "gearshape")
        case .badge: Image(systemName: "app.badge")
        case .github: Image(nsImage: GitHubMark.image)
        case .notifications: Image(systemName: "bell.badge")
        case .agents: Image(systemName: "sparkles")
        case .phone: Image(systemName: "iphone")
        }
    }
}

/// GitHub's Octocat mark, from Primer Octicons (`mark-github-24`), tinted like an SF Symbol.
enum GitHubMark {
    static let image = load()

    private static func load() -> NSImage {
        let url = Bundle.module.url(forResource: "github-mark", withExtension: "svg", subdirectory: "Icons")
        guard let url, let mark = NSImage(contentsOf: url) else {
            return NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "GitHub") ?? NSImage()
        }
        // The toolbar fills a fixed box with each icon; inset the solid mark so it weighs like the outlined symbols.
        let image = NSImage(size: NSSize(width: 24, height: 24), flipped: false) { bounds in
            mark.draw(in: bounds.insetBy(dx: 3, dy: 3))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "GitHub"
        return image
    }
}

struct SettingsPaneView: View {
    let pane: SettingsPane

    var body: some View {
        switch pane {
        case .general: GeneralSettingsPane()
        case .badge: BadgeSettingsPane()
        case .github: GitHubSettingsPane()
        case .notifications: NotificationSettingsPane()
        case .agents: AgentSettingsPane()
        case .phone: PhoneSettingsPane()
        }
    }
}

/// A pane's grouped form, as tall as its content so the window fits it.
struct SettingsForm<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        Form { content }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .frame(width: 480)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A section footer's explanation, in the secondary caption style.
struct SettingsFooter: View {
    let text: String
    var color: Color = .secondary

    init(_ text: String, color: Color = .secondary) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
    }
}

private struct GeneralSettingsPane: View {
    @AppStorage(Preferences.showsMenuBarKey) private var showsMenuBar = Preferences.defaultShowsMenuBar
    @AppStorage(Preferences.dockModeKey) private var dockMode = Preferences.defaultDockMode
    @State private var launchAtLogin = LaunchAtLogin.isEnabled
    @State private var launchError: String?

    var body: some View {
        SettingsForm {
            Section {
                Toggle("Show in menu bar", isOn: $showsMenuBar)
                Picker("Show in Dock", selection: shownDockMode) {
                    Text("Always").tag(DockMode.always)
                    Text("Only while a window is open").tag(DockMode.whileWindowOpen)
                }
                .disabled(!showsMenuBar)
            } footer: {
                if !showsMenuBar {
                    SettingsFooter("Always, while the menu bar item is off, so \(AppName.display) stays reachable.")
                }
            }
            Section {
                Toggle("Launch at login", isOn: $launchAtLogin)
            } footer: {
                if let launchError { SettingsFooter(launchError, color: .red) }
            }
        }
        .onChange(of: launchAtLogin) { _, enabled in
            updateLaunchAtLogin(enabled)
        }
    }

    /// Shows the mode in effect; the stored choice comes back when the menu bar item does.
    private var shownDockMode: Binding<DockMode> {
        Binding(get: { DockMode.effective(dockMode, showsMenuBar: showsMenuBar) }, set: { dockMode = $0 })
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLogin.set(enabled)
            launchError = nil
        } catch {
            launchError = error.userMessage
        }
    }
}

/// The Dock badge, and what it and the menu bar count.
private struct BadgeSettingsPane: View {
    @AppStorage(Preferences.badgesDockKey) private var badgesDock = Preferences.defaultBadgesDock
    @AppStorage(Preferences.badgeInboxKey) private var badgeInbox = Preferences.defaultBadgeInbox
    @AppStorage(Preferences.badgeRowsKey) private var badgeRows = Preferences.defaultBadgeRows
    @AppStorage(Preferences.showsMenuBarKey) private var showsMenuBar = Preferences.defaultShowsMenuBar
    @AppStorage(Preferences.showsInboxKey) private var showsInbox = Preferences.defaultShowsInbox
    @State private var badgeBlocked = false

    var body: some View {
        SettingsForm {
            Section {
                Toggle("Badge the Dock icon", isOn: $badgesDock)
                    .onChange(of: badgesDock) { refreshBadgePermission() }
            } footer: {
                if badgesDock && badgeBlocked {
                    HStack {
                        SettingsFooter("macOS is hiding the badge. Turn on Badges for \(AppName.display) in Notifications settings.")
                        Spacer()
                        Button("Open Settings", action: openNotificationSettings)
                            .controlSize(.small)
                    }
                }
            }
            Section {
                Picker("Inbox", selection: $badgeInbox) {
                    ForEach(BadgeInbox.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .disabled(!showsInbox)
                Picker("PRs", selection: $badgeRows) {
                    ForEach(BadgeRows.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Count in the Dock and menu bar")
            } footer: {
                SettingsFooter("Needs Me Now is PRs approved, failing CI, with changes requested or no reviewer, or marked My Turn. Needs Me adds the trials and drafts to review. Snoozed items never count.")
            }
            .disabled(!badgesDock && !showsMenuBar)
        }
        .onAppear(perform: refreshBadgePermission)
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

private struct GitHubSettingsPane: View {
    @AppStorage(Preferences.pollIntervalKey) private var pollInterval = Preferences.defaultPollInterval
    @AppStorage(Preferences.showsInboxKey) private var showsInbox = Preferences.defaultShowsInbox

    private static let intervals: [Double] = [60, 120, 300, 600, 900]

    var body: some View {
        SettingsForm {
            Section {
                Picker("Check for updates every", selection: $pollInterval) {
                    ForEach(Self.intervals, id: \.self) { seconds in
                        Text("\(Int(seconds) / 60) min").tag(seconds)
                    }
                }
            }
            Section("Inbox") {
                Toggle("Show GitHub inbox", isOn: $showsInbox)
            }
        }
    }
}

private struct NotificationSettingsPane: View {
    @AppStorage(Preferences.notificationsEnabledKey) private var notificationsEnabled = false
    @AppStorage(Preferences.showsInboxKey) private var showsInbox = Preferences.defaultShowsInbox

    var body: some View {
        SettingsForm {
            Section {
                Toggle("Show notifications", isOn: $notificationsEnabled)
            } footer: {
                if !Notifier.isAvailable {
                    SettingsFooter("Unavailable when not running as \(AppName.display).app.")
                }
            }
            Section("Notify about") {
                ForEach(Notifier.Kind.allCases, id: \.self) { kind in
                    NotificationKindToggle(kind: kind)
                        .disabled(kind == .githubNotification && !showsInbox)
                }
            }
            .disabled(!notificationsEnabled)
        }
        .onChange(of: notificationsEnabled) { _, enabled in
            if enabled { Task { await Notifier.requestAuthorization() } }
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
    }
}

/// Which app runs new agent work, and the health of the apps it relies on.
struct AgentSettingsPane: View {
    @Environment(ClaudeHealthMonitor.self) private var health
    var t3Report: T3HealthReport?
    var t3Connection: T3ConnectionModel?

    var body: some View {
        SettingsForm {
            AgentAppSettingsSection(report: t3Report, connection: t3Connection)
            ClaudeCodeSettingsSection(health: health)
        }
    }
}
