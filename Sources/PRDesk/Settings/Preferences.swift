import Foundation
import ServiceManagement

/// UserDefaults keys shared by SettingsView (@AppStorage) and the code that reads them outside views.
enum Preferences {
    static let notificationsEnabledKey = "notificationsEnabled"
    static let pollIntervalKey = "pollIntervalSeconds"
    static let defaultPollInterval: Double = 120
    static let launchAtLoginKey = "launchAtLogin"
    static let inboxInBadgeKey = "inboxInBadge"

    static var notificationsEnabled: Bool { UserDefaults.standard.bool(forKey: notificationsEnabledKey) }

    static var pollInterval: Double {
        let value = UserDefaults.standard.double(forKey: pollIntervalKey)
        return value > 0 ? value : defaultPollInterval
    }

    static func isEnabled(_ kind: Notifier.Kind) -> Bool {
        notificationsEnabled && (UserDefaults.standard.object(forKey: kind.preferenceKey) as? Bool ?? kind.isOnByDefault)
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
