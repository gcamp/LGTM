import SwiftUI

@main
struct PRDeskApp: App {
    @State private var store: AppStore
    private let trialStore: TrialStore

    init() {
        let store = AppStore()
        trialStore = TrialStore(store: store)
        _store = State(initialValue: store)
        if ProcessInfo.processInfo.environment["PRDESK_DEBUG"] != nil {
            DebugCommands.runIfRequested(store: store, trialStore: trialStore)
        } else {
            trialStore.start()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environment(store)
        } label: {
            MenuBarLabel(count: store.attentionCount)
        }
        .menuBarExtraStyle(.window)

        WindowGroup("Review", id: "review", for: ReviewTarget.self) { $target in
            ReviewWindow(target: target)
                .environment(store)
        }

        Settings {
            SettingsView()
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
