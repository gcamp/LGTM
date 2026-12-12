import SwiftUI

@main
struct PRDeskApp: App {
    @State private var store: AppStore
    @State private var poller: PRPoller
    @State private var inbox: InboxPoller
    @State private var hub: ReviewHub
    @State private var projects: ProjectStore
    @State private var quickActions: QuickActionRunner
    @State private var dockPresence = DockPresence()
    private let trialStore: TrialStore

    init() {
        let store = AppStore()
        let poller = PRPoller(store: store)
        let inbox = InboxPoller(store: store)
        _inbox = State(initialValue: inbox)
        let hub = ReviewHub(store: store)
        trialStore = TrialStore(store: store)
        let projects = ProjectStore(store: store)
        _projects = State(initialValue: projects)
        let quickActions = QuickActionRunner(projects: projects)
        _quickActions = State(initialValue: quickActions)
        _store = State(initialValue: store)
        _poller = State(initialValue: poller)
        _hub = State(initialValue: hub)
        if ProcessInfo.processInfo.environment["PRDESK_DEBUG"] != nil {
            DebugCommands.runIfRequested(
                store: store, trialStore: trialStore, poller: poller, inbox: inbox, hub: hub, projects: projects, quickActions: quickActions)
            return
        }
        Notifier.configure()
        LaunchAtLogin.restore()
        poller.start()
        inbox.start()
        trialStore.start()
        projects.start()
        poller.onRefreshed = { Task { await projects.refreshIndex() } }
        quickActions.resumeTracking()
        store.replyStore.onNewReplies = hub.repliesArrived
        store.replyStore.start()
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environment(store)
                .environment(poller)
                .environment(inbox)
                .environment(hub)
                .environment(projects)
                .environment(quickActions)
        } label: {
            MenuBarLabel(store: store)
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
                .onAppear { dockPresence.windowOpened(MainWindow.id) }
                .onDisappear { dockPresence.windowClosed(MainWindow.id) }
        }
        .defaultSize(width: 1500, height: 920)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commands { PRDeskCommands(store: store, hub: hub, poller: poller, inbox: inbox, projects: projects, quickActions: quickActions) }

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

        Settings {
            SettingsView()
                .onAppear { dockPresence.windowOpened("settings") }
                .onDisappear { dockPresence.windowClosed("settings") }
        }
    }
}

struct MenuBarLabel: View {
    let store: AppStore
    @AppStorage(Preferences.inboxInBadgeKey) private var countsInbox = true

    var body: some View {
        let count = store.attentionCount(countingInbox: countsInbox)
        if count > 0 {
            Label("\(count)", systemImage: "arrow.triangle.pull")
                .labelStyle(.titleAndIcon)
        } else {
            Image(systemName: "arrow.triangle.pull")
        }
    }
}
