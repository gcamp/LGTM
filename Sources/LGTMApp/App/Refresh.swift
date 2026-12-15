/// Refresh from the main menu, the Dock menu and the menu bar popover: PRs, the inbox, then the review hub, which
/// reads the fresh PR list.
@MainActor
enum Refresh {
    static func all(poller: PRPoller, inbox: InboxPoller, hub: ReviewHub) async {
        await poller.refresh()
        await inbox.refresh()
        await hub.refresh()
    }
}
