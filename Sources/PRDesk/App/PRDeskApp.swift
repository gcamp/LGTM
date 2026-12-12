import SwiftUI

@main
struct PRDeskApp: App {
    @State private var store: AppStore
    @State private var poller: PRPoller
    @State private var hub: ReviewHub
    @State private var projects: ProjectStore
    @State private var dockPresence = DockPresence()
    private let trialStore: TrialStore

    init() {
        let store = AppStore()
        let poller = PRPoller(store: store)
        let hub = ReviewHub(store: store)
        trialStore = TrialStore(store: store)
        let projects = ProjectStore(store: store)
        _projects = State(initialValue: projects)
        _store = State(initialValue: store)
        _poller = State(initialValue: poller)
        _hub = State(initialValue: hub)
        if ProcessInfo.processInfo.environment["PRDESK_DEBUG"] != nil {
            DebugCommands.runIfRequested(store: store, trialStore: trialStore, poller: poller, hub: hub, projects: projects)
            return
        }
        Notifier.configure()
        poller.start()
        trialStore.start()
        projects.start()
        poller.onRefreshed = { Task { await projects.refreshIndex() } }
        store.replyStore.onNewReplies = hub.repliesArrived
        store.replyStore.start()
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environment(store)
                .environment(poller)
                .environment(hub)
                .environment(projects)
        } label: {
            MenuBarLabel(count: store.attentionCount)
        }
        .menuBarExtraStyle(.window)

        Window("PRDesk", id: MainWindow.id) {
            MainWindow()
                .environment(store)
                .environment(poller)
                .environment(hub)
                .environment(projects)
                .onAppear { dockPresence.windowOpened(MainWindow.id) }
                .onDisappear { dockPresence.windowClosed(MainWindow.id) }
        }
        .defaultSize(width: 1500, height: 920)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .commands { PRDeskCommands(store: store, hub: hub, poller: poller, projects: projects) }

        Settings {
            SettingsView()
                .onAppear { dockPresence.windowOpened("settings") }
                .onDisappear { dockPresence.windowClosed("settings") }
        }
    }
}

struct MenuBarLabel: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Label("\(count)", systemImage: "arrow.triangle.pull")
                .labelStyle(.titleAndIcon)
        } else {
            Image(systemName: "arrow.triangle.pull")
        }
    }
}
