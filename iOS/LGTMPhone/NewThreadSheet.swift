import LGTMSync
import SwiftUI

/// What the Mac's New Thread window does: starts Claude on a project, with its notes and open reviews.
struct NewThreadSheet: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let section: RemoteIndex.Section
    @State private var instructions = ""
    /// The path the user picked; the project's preferred one until then.
    @State private var picked: String?

    var body: some View {
        let checkouts = model.index?.threadCheckouts(for: section) ?? ThreadCheckouts(own: section.checkouts ?? [], all: [])
        let checkout = checkouts.checkout(at: picked) ?? checkouts.preferred
        NavigationStack {
            Form {
                Section {
                    TextField("What should Claude do?", text: $instructions, axis: .vertical).lineLimit(5...)
                } header: {
                    Text(section.title)
                } footer: {
                    Text("Claude starts on the Mac with the project's notes and its open pull requests and trials.")
                }
                Section { picker(checkouts, selected: checkout) }
            }
            .navigationTitle("New Thread")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") { start(at: checkout) }
                        .disabled(checkout == nil || instructions.allSatisfy(\.isWhitespace))
                }
            }
        }
    }

    private func picker(_ checkouts: ThreadCheckouts, selected: Checkout?) -> some View {
        Picker("Repository", selection: Binding(get: { selected?.path }, set: { picked = $0 })) {
            if selected == nil { Text("Choose…").tag(String?.none) }
            ForEach(checkouts.own) { Text($0.name).tag(Optional($0.path)) }
            if !checkouts.others.isEmpty {
                Section("Other Repositories") {
                    ForEach(checkouts.others) { Text($0.name).tag(Optional($0.path)) }
                }
            }
        }
    }

    private func start(at checkout: Checkout?) {
        guard let project = section.projectID, let checkout else { return }
        model.queue(
            .startThread(.init(project: project, checkout: checkout.path, instructions: instructions)), on: "", title: section.title)
        dismiss()
    }
}
