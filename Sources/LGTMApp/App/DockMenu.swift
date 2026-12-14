import AppKit

/// The Dock icon's menu: what needs the user, the unread inbox, and Refresh.
@MainActor
enum DockMenu {
    private static let limit = 8

    static func make(store: AppStore, hub: ReviewHub, poller: PRPoller, inbox: InboxPoller) -> NSMenu {
        let menu = NSMenu()
        let targets = store.attentionTargets
        if !targets.isEmpty {
            menu.addItem(.sectionHeader(title: "Needs You"))
            for target in targets.prefix(limit) {
                guard let item = store.sidebarItem(target) else { continue }
                menu.addItem(ActionItem(title: shortened(item.title)) {
                    hub.selection = target
                    MainWindowOpener.open()
                })
            }
            if targets.count > limit {
                menu.addItem(ActionItem(title: "\(targets.count - limit) More…", handler: MainWindowOpener.open))
            }
        }
        let unread = store.unreadInbox
        if let first = unread.first {
            menu.addItem(ActionItem(title: unread.count == 1 ? "1 Unread Notification" : "\(unread.count) Unread Notifications") {
                hub.openInbox(first.id)
                MainWindowOpener.open()
            })
        }
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        menu.addItem(ActionItem(title: "Refresh") {
            Task {
                await poller.refresh()
                await inbox.refresh()
                await hub.refresh()
            }
        })
        return menu
    }

    private static func shortened(_ title: String) -> String {
        title.count > 60 ? String(title.prefix(59)) + "…" : title
    }

    @MainActor private final class ActionItem: NSMenuItem {
        private let handler: @MainActor () -> Void

        init(title: String, handler: @escaping @MainActor () -> Void) {
            self.handler = handler
            super.init(title: title, action: #selector(run), keyEquivalent: "")
            target = self
        }

        required init(coder: NSCoder) { fatalError("not used") }

        @objc private func run() { handler() }
    }
}
