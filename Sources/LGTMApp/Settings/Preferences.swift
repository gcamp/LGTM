import Foundation
import ServiceManagement

/// UserDefaults keys and defaults shared by SettingsView (@AppStorage) and the code that reads them outside views.
enum Preferences {
    static let notificationsEnabledKey = "notificationsEnabled"
    static let pollIntervalKey = "pollIntervalSeconds"
    static let defaultPollInterval: Double = 120
    static let launchAtLoginKey = "launchAtLogin"
    static let badgeInboxKey = "badgeInbox"
    static let badgeRowsKey = "badgeRows"
    /// The toggle `badgeInbox` replaced, still read for its default.
    private static let inboxInBadgeKey = "inboxInBadge"
    static let showsMenuBarKey = "showsMenuBarItem"
    static let dockModeKey = "dockMode"
    static let badgesDockKey = "badgesDock"
    static let githubUserIdKey = "githubUserId"
    static let showsInboxKey = "showsInbox"
    static let sidebarSortKey = "sidebarSort"
    /// A review's destination the user picked, by review key: "claude" or "github".
    static let reviewDestinationsKey = "reviewDestinations"
    /// Whether Claude may make changes for a review, by review key: "readOnly" or "edit".
    static let claudeAccessKey = "reviewClaudeAccess"
    /// The app new agent runs start in: "claude" (default) or "t3".
    static let agentAppKey = "agentApp"
    static let showsThreadKey = "showsThread"
    static let threadWidthKey = "threadWidth"
    /// Whether diffs leave out whitespace-only changes, like GitHub's "Hide whitespace".
    static let hidesWhitespaceKey = "hidesWhitespace"

    static let defaultShowsInbox = true
    static let defaultHidesWhitespace = true
    static let defaultBadgesDock = true
    static let defaultBadgeRows = BadgeRows.needsMe
    static let defaultShowsMenuBar = false
    static let defaultDockMode = DockMode.always

    static var notificationsEnabled: Bool { UserDefaults.standard.bool(forKey: notificationsEnabledKey) }

    static var pollInterval: Double {
        let value = UserDefaults.standard.double(forKey: pollIntervalKey)
        return value > 0 ? value : defaultPollInterval
    }

    static var showsInbox: Bool { bool(showsInboxKey, default: defaultShowsInbox) }
    static var badgeInbox: BadgeInbox {
        UserDefaults.standard.string(forKey: badgeInboxKey).flatMap(BadgeInbox.init(rawValue:)) ?? defaultBadgeInbox
    }
    static var defaultBadgeInbox: BadgeInbox { bool(inboxInBadgeKey, default: true) ? .unread : .nothing }
    static var badgeRows: BadgeRows {
        UserDefaults.standard.string(forKey: badgeRowsKey).flatMap(BadgeRows.init(rawValue:)) ?? defaultBadgeRows
    }
    static var sidebarSort: SidebarSort {
        UserDefaults.standard.string(forKey: sidebarSortKey).flatMap(SidebarSort.init(rawValue:)) ?? .newest
    }
    static var badgesDock: Bool { bool(badgesDockKey, default: defaultBadgesDock) }
    static var showsMenuBar: Bool { bool(showsMenuBarKey, default: defaultShowsMenuBar) }

    static var dockMode: DockMode {
        UserDefaults.standard.string(forKey: dockModeKey).flatMap(DockMode.init(rawValue:)) ?? defaultDockMode
    }

    static var effectiveDockMode: DockMode { DockMode.effective(dockMode, showsMenuBar: showsMenuBar) }

    private static func bool(_ key: String, default value: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? value
    }

    static func isEnabled(_ kind: Notifier.Kind) -> Bool {
        if kind == .githubNotification && !showsInbox { return false }
        return notificationsEnabled && (UserDefaults.standard.object(forKey: kind.preferenceKey) as? Bool ?? kind.isOnByDefault)
    }
}

/// The login item follows the bundle's path, so a renamed or moved app re-registers itself at launch.
enum LaunchAtLogin {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ enabled: Bool) throws {
        UserDefaults.standard.set(enabled, forKey: Preferences.launchAtLoginKey)
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    /// Records a login item registered before the setting was stored, and restores one the system lost.
    static func restore() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Preferences.launchAtLoginKey) == nil {
            defaults.set(isEnabled, forKey: Preferences.launchAtLoginKey)
        } else if defaults.bool(forKey: Preferences.launchAtLoginKey), !isEnabled {
            try? SMAppService.mainApp.register()
        }
    }
}
