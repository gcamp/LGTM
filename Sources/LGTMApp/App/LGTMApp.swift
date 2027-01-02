import SwiftUI

@main
struct LGTM: App {
    @State private var store: AppStore
    @State private var poller: PRPoller
    @State private var inbox: InboxPoller
    @State private var hub: ReviewHub
    @State private var projects: ProjectStore
    @State private var quickActions: QuickActionRunner
    @State private var actions: ReviewActions
    @State private var dockPresence: DockPresence
    @State private var claudeHealth = ClaudeHealthMonitor()
    @State private var phoneSync: PhoneSync
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @AppStorage(Preferences.showsMenuBarKey) private var showsMenuBar = Preferences.defaultShowsMenuBar
    @AppStorage(Preferences.dockModeKey) private var dockMode = Preferences.defaultDockMode
    private let trialStore: TrialStore
    private let snoozeWaker: SnoozeWaker
    private let storeChanges: StoreChangeObserver
    private let feedbackJudge: FeedbackJudge
    private var linkServer: LinkServer?
    private var publishRequests: PublishRequestRunner?
    /// Debug runs render offscreen and must not open the real window.
    private let isDebugRun: Bool

    init() {
        let store = AppStore()
        let poller = PRPoller(store: store)
        let inbox = InboxPoller(store: store)
        _inbox = State(initialValue: inbox)
        let hub = ReviewHub(store: store)
        let trialStore = TrialStore(store: store)
        self.trialStore = trialStore
        let snoozeWaker = SnoozeWaker(store: store)
        self.snoozeWaker = snoozeWaker
        let feedbackJudge = FeedbackJudge(store: store)
        self.feedbackJudge = feedbackJudge
        let projects = ProjectStore(store: store)
        _projects = State(initialValue: projects)
        let quickActions = QuickActionRunner(projects: projects)
        hub.quickActions = quickActions
        let actions = ReviewActions(hub: hub, quickActions: quickActions, refresh: poller.refresh)
        _actions = State(initialValue: actions)
        storeChanges = StoreChangeObserver(
            reloads: [trialStore.scheduleReload, projects.scheduleReload, store.replyStore.scheduleReload, store.reloadSnoozes])
        _quickActions = State(initialValue: quickActions)
        let phoneSync = PhoneSync(projects: projects, actions: actions, poller: poller, inbox: inbox)
        _phoneSync = State(initialValue: phoneSync)
        _store = State(initialValue: store)
        _poller = State(initialValue: poller)
        _hub = State(initialValue: hub)
        let dockPresence = DockPresence()
        _dockPresence = State(initialValue: dockPresence)
        isDebugRun = DebugEnvironment.command != nil
        if let command = DebugEnvironment.command {
            let app = DebugApp(
                store: store, trialStore: trialStore, poller: poller, inbox: inbox, hub: hub, projects: projects, quickActions: quickActions,
                actions: actions)
            // Debug runs wait on replies the CLI writes, so they listen for its changes like the app does.
            storeChanges.start()
            DebugCommands.run(command, app: app)
            return
        }
        WaitTracker.shared.isEnabled = true
        Telemetry.countRequests(in: .shared)
        try? Telemetry.prune()
        Task {
            await ConversationCache.prune()
            for folder in [LaunchCache.peopleFolder, LaunchCache.suggestionsFolder] {
                LaunchCache.prune(folder, olderThan: .now.addingTimeInterval(-LaunchCache.lifetime))
            }
        }
        Notifier.configure()
        LaunchAtLogin.restore()
        let dockBadge = DockBadge(hub: hub)
        AppDelegate.onLaunch = {
            dockPresence.showsAlways = Preferences.effectiveDockMode == .always
            dockBadge.start()
        }
        Notifier.onThreadOpened = { id in
            if let target = store.inboxFolding.row(of: id) {
                hub.navigation.selection = target
            } else {
                guard inbox.item(id) != nil else { return false }
                hub.navigation.openInbox(id)
            }
            MainWindowOpener.open()
            return true
        }
        let openLink: @MainActor @Sendable (DeepLink) -> Void = { link in
            switch link {
            case .trial(let id):
                trialStore.scheduleReload()
                hub.navigation.open(.review(.trial(id)))
            case .project(let id):
                projects.scheduleReload()
                hub.navigation.open(.project(id))
            case .pullRequest(let ref):
                hub.navigation.open(.review(.pullRequest(ref)))
            }
            MainWindowOpener.open()
        }
        AppDelegate.onOpenLink = openLink
        linkServer = LinkServer(onOpen: openLink)
        linkServer?.start()
        store.onPullRequestsClosed = inbox.markDone(aboutPullRequests:)
        AppDelegate.dockMenu = { DockMenu.make(store: store, hub: hub, poller: poller, inbox: inbox) }
        Notifier.onReviewOpened = { key in
            switch SnoozeSubject(key: key) {
            case .review(let target)?:
                guard store.sidebarItem(target) != nil else { return false }
                hub.navigation.selection = target
            case .project(let id)?: hub.navigation.open(.project(id))
            case nil: return false
            }
            MainWindowOpener.open()
            return true
        }
        if !isDebugRun {
            poller.onLeftOpenList = { prs in
                Task {
                    for pr in prs {
                        do { try await ClosedPRCleanup.clean(pr, store: store, hub: hub, runner: quickActions) }
                        catch { NSLog("LGTM: couldn't check cleanup for \(pr.id): \(error)") }
                    }
                }
            }
        }
        hub.prefetcher.isOn = true
        poller.start()
        inbox.start()
        trialStore.start()
        projects.start()
        poller.onRefreshed = {
            Task { await projects.refreshIndex() }
            Task { await snoozeWaker.pullRequestsRefreshed() }
            Task { await feedbackJudge.judgeNewFeedback() }
            phoneSync.publishSoon()
        }
        feedbackJudge.onDismissed = phoneSync.publishSoon
        snoozeWaker.start()
        claudeHealth.start()
        quickActions.resumeTracking()
        store.replyStore.onNewReplies = { key, replies in
            hub.repliesArrived(key, replies)
            phoneSync.changed(on: key)
            Task { await hub.refetchConversation(of: key) }
        }
        hub.onConversationChanged = { phoneSync.changed(on: $0.storageKey) }
        store.replyStore.start()
        storeChanges.start()
        publishRequests = PublishRequestRunner { request in await actions.publish(request) }
        publishRequests?.start()
        phoneSync.start()
    }

    var body: some Scene {
        MenuBarExtra(isInserted: $showsMenuBar) {
            MenuContentView()
                .environment(store)
                .environment(poller)
                .environment(inbox)
                .environment(hub)
                .environment(projects)
                .environment(quickActions)
                .environment(actions)
        } label: {
            MenuBarLabel(hub: hub).modifier(CapturesOpenWindow())
        }
        .menuBarExtraStyle(.window)

        Window(AppName.display, id: MainWindow.id) {
            MainWindow()
                .environment(store)
                .environment(poller)
                .environment(inbox)
                .environment(hub)
                .environment(projects)
                .environment(quickActions)
                .environment(actions)
                .environment(claudeHealth)
                .modifier(CapturesOpenWindow())
                .onAppear { dockPresence.windowOpened(MainWindow.id) }
                .onDisappear { dockPresence.windowClosed(MainWindow.id) }
        }
        .defaultSize(width: 1500, height: 920)
        // Without the menu bar item, launching the app is how the user gets to it.
        .defaultLaunchBehavior(showsMenuBar || isDebugRun ? .suppressed : .presented)
        .restorationBehavior(.disabled)
        .onChange(of: showsInDockAlways) { _, always in dockPresence.showsAlways = always }
        .commands { LGTMCommands(
                store: store, hub: hub, poller: poller, inbox: inbox, projects: projects, quickActions: quickActions, actions: actions) }

        Window("History", id: HistoryWindow.id) {
            HistoryWindow()
                .environment(store)
                .environment(hub)
                .environment(inbox)
                .onAppear { dockPresence.windowOpened(HistoryWindow.id) }
                .onDisappear { dockPresence.windowClosed(HistoryWindow.id) }
        }
        .defaultSize(width: 520, height: 640)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Window("Cleanup", id: CleanupWindow.id) {
            CleanupWindow()
                .environment(hub)
                .environment(store)
                .environment(quickActions)
                .onAppear { dockPresence.windowOpened(CleanupWindow.id) }
                .onDisappear { dockPresence.windowClosed(CleanupWindow.id) }
        }
        .defaultSize(width: 680, height: 640)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        WindowGroup("Quick Action", id: QuickActionWindow.id, for: QuickActionRequest.self) { $request in
            if let request {
                QuickActionWindow(request: request)
                    .environment(store)
                    .environment(quickActions)
                    .onAppear { dockPresence.windowOpened(request.id) }
                    .onDisappear { dockPresence.windowClosed(request.id) }
            }
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        WindowGroup("Smart Action", id: SmartActionWindow.id, for: SmartActionRequest.self) { $request in
            if let request {
                SmartActionWindow(request: request)
                    .environment(store)
                    .environment(quickActions)
                    .environment(actions)
                    .onAppear { dockPresence.windowOpened(request.id) }
                    .onDisappear { dockPresence.windowClosed(request.id) }
            }
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        WindowGroup("New Thread", id: ProjectThreadWindow.id, for: ProjectThreadRequest.self) { $request in
            if let request {
                ProjectThreadWindow(request: request)
                    .environment(store)
                    .environment(projects)
                    .environment(quickActions)
                    .onAppear { dockPresence.windowOpened(request.id) }
                    .onDisappear { dockPresence.windowClosed(request.id) }
            }
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Settings {
            SettingsView()
                .environment(claudeHealth)
                .environment(phoneSync)
                .onAppear { dockPresence.windowOpened("settings") }
                .onDisappear { dockPresence.windowClosed("settings") }
        }
    }
}

extension LGTM {
    private var showsInDockAlways: Bool { DockMode.effective(dockMode, showsMenuBar: showsMenuBar) == .always }
}

struct MenuBarLabel: View {
    let hub: ReviewHub
    @AppStorage(Preferences.badgeInboxKey) private var badgeInbox = Preferences.defaultBadgeInbox
    @AppStorage(Preferences.badgeRowsKey) private var badgeRows = Preferences.defaultBadgeRows

    var body: some View {
        let count = hub.badgeCount(inbox: badgeInbox, rows: badgeRows)
        if count > 0 {
            Label { Text("\(count)") } icon: { Image(nsImage: Octicon.gitPullRequest.templateImage()) }
                .labelStyle(.titleAndIcon)
        } else {
            Image(nsImage: Octicon.gitPullRequest.templateImage())
        }
    }
}

/// Hands `openWindow` to AppKit callbacks once the menu bar label or the main window exists.
struct CapturesOpenWindow: ViewModifier {
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear { MainWindowOpener.action = openWindow }
    }
}
