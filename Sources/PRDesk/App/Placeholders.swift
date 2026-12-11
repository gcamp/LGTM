import SwiftUI

// Placeholders replaced by the GitHub/menu and review work streams.
struct MenuContentView: View {
    var body: some View { Text("PRDesk").padding() }
}

struct ReviewWindowPlaceholder: View {
    let trialID: TrialID?
    var body: some View { Text(trialID ?? "No trial") }
}

struct SettingsView: View {
    var body: some View { Text("Settings").padding() }
}
