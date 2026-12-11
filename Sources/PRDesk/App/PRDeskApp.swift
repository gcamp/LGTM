import SwiftUI

@main
struct PRDeskApp: App {
    @State private var store = AppStore()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environment(store)
        } label: {
            MenuBarLabel(count: store.attentionCount)
        }
        .menuBarExtraStyle(.window)

        WindowGroup("Review", id: "review", for: TrialID.self) { $trialID in
            ReviewWindowPlaceholder(trialID: trialID)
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
