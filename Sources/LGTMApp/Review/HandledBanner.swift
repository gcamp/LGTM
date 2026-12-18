import SwiftUI

/// Marks a changes-requested PR's review as dealt with, or takes the mark back.
struct HandledButton: View {
    @Environment(AppStore.self) private var store
    let pr: RemotePR

    var body: some View {
        if pr.handled {
            Button("Unmark as Handled") { store.setHandled(false, for: pr) }
                .help("Unmark as Handled (⇧⌘H)")
        } else {
            Button("Mark as Handled", systemImage: "checkmark.circle") { store.setHandled(true, for: pr) }
                .buttonStyle(.borderedProminent)
                .help("Mark as Handled (⇧⌘H)")
        }
    }
}
