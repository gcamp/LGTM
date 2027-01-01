import AppKit
import UserNotifications

/// Posts user notifications; clicking one opens its URL. A no-op outside a bundled .app (e.g. `swift run`).
enum Notifier {
    enum Kind: String, CaseIterable {
        case ciFailed, changesRequested, readyToMerge, claudeReplied, quickActionFinished, githubNotification, snoozeEnded,
             claudeCode

        var preferenceKey: String { "notify.\(rawValue)" }

        var label: String {
            switch self {
            case .ciFailed: "CI failed"
            case .changesRequested: "Changes requested"
            case .readyToMerge: "Ready to merge"
            case .claudeReplied: "Claude replied"
            case .quickActionFinished: "Quick action finished"
            case .githubNotification: "GitHub notifications"
            case .snoozeEnded: "Snoozed review or project is back"
            case .claudeCode: "Claude Code update broke review delivery"
            }
        }

        /// The inbox can be busy, so its banners are opt-in.
        var isOnByDefault: Bool { self != .githubNotification }
    }

    private static let delegate = NotificationDelegate()

    /// Called with the thread id when the user clicks a GitHub notification banner; false opens its page in the browser.
    @MainActor static var onThreadOpened: ((String) -> Bool)?
    /// Called with `SnoozeSubject.key` when the user clicks a banner about a review or project; false falls back to its URL.
    @MainActor static var onReviewOpened: ((String) -> Bool)?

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
        // Badge is asked for too: macOS hides the Dock badge unless the app may badge.
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    /// Whether macOS lets LGTM badge its Dock icon; nil until the user has been asked.
    static func badgeAllowed() async -> Bool? {
        guard isAvailable else { return nil }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard settings.authorizationStatus != .notDetermined else { return nil }
        return settings.badgeSetting == .enabled
    }

    static func post(
        title: String, body: String, url: URL?, kind: Kind = .claudeReplied, threadId: String? = nil, reviewKey: String? = nil
    ) {
        guard isAvailable, Preferences.isEnabled(kind) else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        var info: [String: String] = [:]
        if let url { info["url"] = url.absoluteString }
        if let threadId { info["thread"] = threadId }
        if let reviewKey { info["review"] = reviewKey }
        content.userInfo = info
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
        let info = response.notification.request.content.userInfo
        let url = (info["url"] as? String).flatMap(URL.init(string:))
        let thread = info["thread"] as? String
        let review = info["review"] as? String
        await MainActor.run {
            if let thread, Notifier.onThreadOpened?(thread) == true { return }
            if let review, Notifier.onReviewOpened?(review) == true { return }
            if let url { _ = NSWorkspace.shared.open(url) }
        }
    }

    // The app counts as frontmost while its menu is open; show banners anyway.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
