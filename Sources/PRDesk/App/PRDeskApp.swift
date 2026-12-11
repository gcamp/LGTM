import SwiftUI

@main
struct PRDeskApp: App {
    @State private var store: AppStore
    @State private var poller: PRPoller
    @State private var dockPresence = DockPresence()
    private let trialStore: TrialStore

    init() {
        let store = AppStore()
        let poller = PRPoller(store: store)
        trialStore = TrialStore(store: store)
        _store = State(initialValue: store)
        _poller = State(initialValue: poller)
        if ProcessInfo.processInfo.environment["PRDESK_DEBUG"] != nil {
            DebugCommands.runIfRequested(store: store, trialStore: trialStore)
            return
        }
        Notifier.configure()
        poller.start()
        trialStore.start()
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environment(store)
                .environment(poller)
        } label: {
            MenuBarLabel(count: store.attentionCount)
        }
        .menuBarExtraStyle(.window)

        WindowGroup("Review", id: "review", for: ReviewTarget.self) { $target in
            ReviewWindow(target: target)
                .environment(store)
                .onAppear { dockPresence.windowOpened("review-\(target.map(\.storageKey) ?? "")") }
                .onDisappear { dockPresence.windowClosed("review-\(target.map(\.storageKey) ?? "")") }
        }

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
