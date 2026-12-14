import Foundation

/// The review or project selected when the app last ran, selected again at launch once its row is back.
enum LastSelection {
    private static let key = "lastSelection"

    /// Inbox threads come and go, so only a review or a project is kept; debug runs neither read nor write it.
    static func save(_ items: Set<SidebarSelection>) {
        guard DebugEnvironment.command == nil else { return }
        guard items.count == 1, let item = items.first, !isInbox(item), let data = try? JSONEncoder().encode(item) else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        UserDefaults.standard.set(data, forKey: key)
    }

    static func load() -> SidebarSelection? {
        guard DebugEnvironment.command == nil, let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(SidebarSelection.self, from: data)
    }

    private static func isInbox(_ item: SidebarSelection) -> Bool {
        if case .inbox = item { return true }
        return false
    }
}
