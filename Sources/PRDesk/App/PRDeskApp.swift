import SwiftUI

@main
struct PRDeskApp: App {
    @State private var store: AppStore
    @State private var poller: PRPoller

    init() {
        let store = AppStore()
        let poller = PRPoller(store: store)
        _store = State(initialValue: store)
        _poller = State(initialValue: poller)
        Notifier.configure()
        poller.start()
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
