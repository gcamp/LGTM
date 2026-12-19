import SwiftUI

/// LGTM on the iPhone: reads what the Mac published to the relay and queues actions for it to run.
@main
struct LGTMPhoneApp: App {
    @State private var model = PhoneModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if model.pairing == nil {
                    PairingView()
                } else {
                    IndexView()
                }
            }
            .environment(model)
            .onOpenURL { model.open($0) }
            .task { model.openDebugLinks() }
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { model.startRefreshing() } else { model.stopRefreshing() }
            }
        }
    }
}
