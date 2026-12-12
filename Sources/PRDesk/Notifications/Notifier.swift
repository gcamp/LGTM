import AppKit
import UserNotifications

/// Posts user notifications; clicking one opens its URL. A no-op outside a bundled .app (e.g. `swift run`).
enum Notifier {
    enum Kind: String, CaseIterable {
        case ciFailed, changesRequested, readyToMerge, claudeReplied, quickActionFinished

        var preferenceKey: String { "notify.\(rawValue)" }

        var label: String {
            switch self {
            case .ciFailed: "CI failed"
            case .changesRequested: "Changes requested"
            case .readyToMerge: "Ready to merge"
            case .claudeReplied: "Claude replied"
            case .quickActionFinished: "Quick action finished"
            }
        }
    }

    private static let delegate = NotificationDelegate()

    /// UNUserNotificationCenter traps without a bundle identifier.
    static var isAvailable: Bool { Bundle.main.bundleIdentifier != nil }

    /// Call at launch so clicks on notifications delivered before this run are still handled.
    static func configure() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().delegate = delegate
    }

    @discardableResult
    static func requestAuthorization() async -> Bool {
        guard isAvailable else { return false }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    static func post(title: String, body: String, url: URL?, kind: Kind = .claudeReplied) {
        guard isAvailable, Preferences.isEnabled(kind) else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let url { content.userInfo = ["url": url.absoluteString] }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        Task { await deliver(request) }
    }

    private static func deliver(_ request: UNNotificationRequest) async {
        guard await requestAuthorization() else { return }
        try? await UNUserNotificationCenter.current().add(request)
    }
}

private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, Sendable {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let string = response.notification.request.content.userInfo["url"] as? String,
              let url = URL(string: string) else { return }
        await MainActor.run { _ = NSWorkspace.shared.open(url) }
    }

    // The app counts as frontmost while its menu is open; show banners anyway.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
