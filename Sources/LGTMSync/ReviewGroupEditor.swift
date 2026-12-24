import SwiftUI

/// Snapshot the choices when the editor opens. The Mac checks the original group again on save.
public struct ReviewGroupDraft: Identifiable {
    public struct Choice: Identifiable {
        public let id: String
        let title: String
        let subtitle: String

        public init(id: String, title: String, subtitle: String) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
        }
    }

    public let id = UUID()
    public let original: ReviewGroup?
    let projectID: String?
    let choices: [Choice]
    let selected: Set<String>

    public init(original: ReviewGroup?, projectID: String?, selected: [String], choices: [Choice], groups: [ReviewGroup]) {
        self.original = original
        self.projectID = projectID
        self.selected = Set(original?.members ?? selected)
        let taken = Set(groups.filter { $0.id != original?.id }.flatMap(\.members))
        let available = choices.filter { !taken.contains($0.id) }
        // Keep unavailable members visible and removable, including PRs that have since closed.
        let missing = (original?.members ?? []).filter { key in !available.contains { $0.id == key } }
        let initial = self.selected
        self.choices = missing.map { Choice(id: $0, title: $0, subtitle: "Not listed") }
            + available.filter { initial.contains($0.id) } + available.filter { !initial.contains($0.id) }
    }
}

public struct ReviewGroupEditor: View {
    @Environment(\.dismiss) private var dismiss
    let draft: ReviewGroupDraft
    let save: (ReviewGroup?) -> Void
    @State private var name: String
    @State private var selected: Set<String>
    @State private var deleting = false

    public init(_ draft: ReviewGroupDraft, save: @escaping (ReviewGroup?) -> Void) {
        self.draft = draft
        self.save = save
        _name = State(initialValue: draft.original?.name ?? "")
        _selected = State(initialValue: draft.selected)
    }

    public var body: some View {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.original == nil ? "New Group" : "Edit Group").font(.headline)
            TextField("Shared goal", text: $name).textFieldStyle(.roundedBorder)
            Text("Choose the trials and PRs that should ship together. Their projects stay the same.")
                .foregroundStyle(.secondary)
            List(draft.choices) { choice in
                Toggle(isOn: Binding(get: { selected.contains(choice.id) }, set: { on in
                    if on { selected.insert(choice.id) } else { selected.remove(choice.id) }
                })) {
                    VStack(alignment: .leading) {
                        Text(choice.title)
                        Text(choice.subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                if draft.original != nil {
                    Button("Dissolve…", role: .destructive) { deleting = true }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Save") {
                    let members = draft.choices.map(\.id).filter(selected.contains)
                    save(ReviewGroup(id: draft.original?.id ?? draft.id, projectID: draft.projectID, name: title, members: members))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(title.isEmpty || selected.isEmpty || (draft.original == nil && selected.count < 2))
            }
        }
        .padding()
        .confirmationDialog("Dissolve this group? Its trials and PRs will stay in place.", isPresented: $deleting, titleVisibility: .visible) {
            Button("Dissolve Group", role: .destructive) { save(nil); dismiss() }
        }
    }
}
