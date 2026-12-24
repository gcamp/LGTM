import AppKit
import Observation
import SwiftUI

/// Where the app shows besides its windows. Without the menu bar item the Dock is the only way back, so it stays.
enum DockMode: String, CaseIterable {
    case always, whileWindowOpen

    /// The one rule for what the Dock does; the stored choice is kept for when the menu bar item returns.
    static func effective(_ mode: DockMode, showsMenuBar: Bool) -> DockMode {
        showsMenuBar ? mode : .always
    }
}

/// Shows the app in the Dock and Cmd-Tab, with its main menu, always or only while any of its windows is open.
@MainActor
@Observable
final class DockPresence {
    typealias PolicySetter = @MainActor (NSApplication.ActivationPolicy) -> Void

    /// Keeps the app regular with no window open.
    var showsAlways = false {
        didSet { update() }
    }

    @ObservationIgnored private var openWindows: Set<String> = []
    @ObservationIgnored private let setPolicy: PolicySetter
    /// The app launches regular, so LaunchServices brings it to the front; menu bar mode turns it accessory after.
    @ObservationIgnored private var applied: NSApplication.ActivationPolicy

    init(launchPolicy: NSApplication.ActivationPolicy = .regular, setPolicy: @escaping PolicySetter = DockPresence.applyToApp) {
        applied = launchPolicy
        self.setPolicy = setPolicy
    }

    var isRegular: Bool { showsAlways || !openWindows.isEmpty }

    func windowOpened(_ id: String) {
        guard openWindows.insert(id).inserted else { return }
        update()
    }

    func windowClosed(_ id: String) {
        guard openWindows.remove(id) != nil else { return }
        update()
    }

    private func update() {
        let policy: NSApplication.ActivationPolicy = isRegular ? .regular : .accessory
        guard policy != applied else { return }
        applied = policy
        setPolicy(policy)
    }

    static func applyToApp(_ policy: NSApplication.ActivationPolicy) {
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        // An accessory app that turns regular only shows its menu bar once activated again.
        if policy == .regular { DispatchQueue.main.async { NSApp.activate() } }
    }
}

/// The Dock icon's badge: the menu bar's count, kept live.
@MainActor
final class DockBadge {
    /// What the user picked for the badge.
    private struct Settings: Equatable {
        var inbox = Preferences.badgeInbox
        var rows = Preferences.badgeRows
        var enabled = Preferences.badgesDock
    }

    private let hub: ReviewHub
    private let show: @MainActor (String?) -> Void
    private var defaultsObserver: NSObjectProtocol?
    private var settings = Settings()
    /// Which count is on the Dock; observation can't be canceled, so a change seen by an older one is ignored.
    private var generation = 0

    init(hub: ReviewHub, show: @escaping @MainActor (String?) -> Void = DockBadge.showOnDock) {
        self.hub = hub
        self.show = show
    }

    static func label(count: Int, enabled: Bool) -> String? {
        enabled && count > 0 ? "\(count)" : nil
    }

    func start() {
        follow()
        if Preferences.badgesDock { Task { await Notifier.requestAuthorization() } }
    }

    /// Shows the count and keeps it live.
    func follow() {
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.settingsChanged() }
        }
        update()
    }

    /// Posted for every default the app or AppKit writes, few of them the badge's.
    private func settingsChanged() {
        let current = Settings()
        guard current != settings else { return }
        settings = current
        update()
    }

    private func update() {
        generation += 1
        let observed = generation
        let label = withObservationTracking {
            Self.label(count: hub.badgeCount(inbox: settings.inbox, rows: settings.rows), enabled: settings.enabled)
        } onChange: { [weak self] in
            Task { @MainActor in self?.countChanged(since: observed) }
        }
        show(label)
    }

    private func countChanged(since observed: Int) {
        if observed == generation { update() }
    }

    static func showOnDock(_ label: String?) {
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
    }
}

/// Opens the main window from AppKit callbacks (a Dock click), with an `openWindow` a view handed over.
@MainActor
enum MainWindowOpener {
    static var action: OpenWindowAction?

    static func open() {
        if let action {
            action(id: MainWindow.id)
        } else {
            NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("\(MainWindow.id)-") == true }?.makeKeyAndOrderFront(nil)
        }
        NSApp.activate()
    }
}

/// Keeps the app alive without windows and brings the main window back on a Dock click.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by the app before launch: applies the Dock settings once NSApp is ready.
    @MainActor static var onLaunch: (() -> Void)?
    @MainActor static var dockMenu: (() -> NSMenu)?
    /// Set by the app before launch: opens an `lgtm://` link.
    @MainActor static var onOpenLink: (@MainActor (DeepLink) -> Void)?

    @MainActor func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        Self.dockMenu?()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { Self.onLaunch?() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            for link in urls.compactMap(DeepLink.init(url:)) { Self.onOpenLink?(link) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows else { return true }
        MainActor.assumeIsolated { MainWindowOpener.open() }
        return false
    }
}
