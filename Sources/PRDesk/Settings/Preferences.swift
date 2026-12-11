import Foundation

/// UserDefaults keys shared by SettingsView (@AppStorage) and the code that reads them outside views.
enum Preferences {
    static let notificationsEnabledKey = "notificationsEnabled"
    static let pollIntervalKey = "pollIntervalSeconds"
    static let defaultPollInterval: Double = 120

    static var notificationsEnabled: Bool { UserDefaults.standard.bool(forKey: notificationsEnabledKey) }

    static var pollInterval: Double {
        let value = UserDefaults.standard.double(forKey: pollIntervalKey)
        return value > 0 ? value : defaultPollInterval
    }

    static func isEnabled(_ kind: Notifier.Kind) -> Bool {
        notificationsEnabled && (UserDefaults.standard.object(forKey: kind.preferenceKey) as? Bool ?? true)
    }
}
