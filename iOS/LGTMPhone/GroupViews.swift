import LGTMSync
import SwiftUI

let groupSymbol = "shippingbox"

/// A group's row: its name and how far it is from shipping, as on the Mac. Its reviews are the rows under it.
struct GroupRow<Commands: View>: View {
    @Environment(\.colorScheme) private var scheme
    let group: RemoteIndex.Group
    @ViewBuilder let commands: Commands

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: groupSymbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 34, height: 34)
                .background(.tint.opacity(0.15), in: .rect(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                Text(group.group.name).fontWeight(.semibold).lineLimit(2)
                Text(group.progress?.label ?? "Waiting for the Mac")
                    .font(.caption)
                    .foregroundStyle(group.progress?.isReady == true ? Glyph(status: .readyToMerge, scheme: scheme).color : .secondary)
            }
            Spacer(minLength: 0)
            // The label takes the taps, so the 44 points go on it: a frame around the menu leaves only the dots.
            Menu { commands } label: {
                Label("Group Actions", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
        }
    }
}

/// The review a new group starts from, and the section its others come from.
struct GroupingRequest: Identifiable {
    let item: RemoteIndex.Item
    let section: RemoteIndex.Section
    var id: String { item.key }
}

/// Picks what ships with a review, from its own project or from the loose ones.
struct NewGroupSheet: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: GroupingRequest
    @State private var name = ""
    @State private var picked: Set<String> = []

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (optional)", text: $name)
                } footer: {
                    Text("The Mac names it after its reviews if you don't.")
                }
                Section("Ships with “\(request.item.title)”") {
                    ForEach(request.section.items.filter { $0.key != request.item.key }) { item in row(item) }
                }
            }
            .navigationTitle("New Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Create", action: create).disabled(picked.isEmpty) }
            }
        }
    }

    private func row(_ item: RemoteIndex.Item) -> some View {
        Button {
            if picked.remove(item.key) == nil { picked.insert(item.key) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title).lineLimit(2)
                    Text(request.section.group(of: item).map { "In \($0.group.name)" } ?? item.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if picked.contains(item.key) { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(picked.contains(item.key) ? .isSelected : [])
    }

    private func create() {
        let members = [request.item.target] + request.section.items.filter { picked.contains($0.key) }.map(\.target)
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        model.edit(.create(id: UUID(), name: name, members: members), title: name.isEmpty ? request.item.title : name)
        dismiss()
    }
}

/// What the Mac's Smart Publish window does, for a group: publishes what isn't out, then Claude links the PRs.
struct SmartPublishSheet: View {
    @Environment(PhoneModel.self) private var model
    let id: ReviewGroup.ID

    var body: some View {
        let (group, items) = model.group(id)
        let unpublished = items.filter(\.can.publish)
        SmartActionSheet(
            title: "Smart Publish", group: group, items: items,
            footer: unpublished.isEmpty ? "Claude edits each PR's description to link the others."
                : "Claude removes internal references, the Mac publishes \(unpublished.count) of \(items.count), then Claude edits each PR's description to link the others.",
            startTitle: unpublished.isEmpty ? "Link" : "Publish", acting: unpublished, canStart: items.count > 1,
            offersAsIs: !unpublished.isEmpty && model.publishFailed(on: "", group: id)
        ) { item in
            item.can.publish ? nil : "Published"
        } start: { branches, instructions, asIs in
            .smartPublish(.init(
                group: id, members: items.map(\.target), publishing: branches, instructions: instructions, asIs: asIs))
        }
    }
}

/// What the Mac's Smart Deploy window does, for a group: Claude deploys the ready PRs in the order they need.
struct SmartDeploySheet: View {
    @Environment(PhoneModel.self) private var model
    let id: ReviewGroup.ID

    var body: some View {
        let (group, items) = model.group(id)
        let ready = items.filter { group?.deployable?.contains($0.key) == true }
        SmartActionSheet(
            title: "Smart Deploy", group: group, items: items,
            footer: ShipProgress.deploySummary(ready: ready.count, of: items.count), startTitle: "Deploy", acting: ready,
            canStart: ready.count > 1
        ) { item in
            ready.contains(item) ? nil : item.can.publish ? "Not published" : item.status ?? "Not ready"
        } start: { branches, instructions, _ in
            .smartDeploy(.init(group: id, deploying: branches, instructions: instructions))
        }
    }
}

extension PhoneModel {
    /// A group and its reviews as the Mac last published them.
    fileprivate func group(_ id: ReviewGroup.ID) -> (RemoteIndex.Group?, [RemoteIndex.Item]) {
        let section = index?.sections.first { $0.groups?.contains { $0.id == id } == true }
        let group = section?.groups?.first { $0.id == id }
        return (group, group?.group.members.compactMap { key in section?.items.first { $0.key == key } } ?? [])
    }
}

/// A group's reviews, a field for optional instructions, and the button that queues the action.
private struct SmartActionSheet: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let title: String
    let group: RemoteIndex.Group?
    let items: [RemoteIndex.Item]
    let footer: String
    let startTitle: String
    /// The reviews whose branches the Mac checks haven't moved.
    let acting: [RemoteIndex.Item]
    let canStart: Bool
    /// The last try failed, so Claude's cleanup can be skipped.
    var offersAsIs = false
    /// Why a review is treated apart from the others.
    let note: (RemoteIndex.Item) -> String?
    let start: (_ branches: [RemoteAction.SmartPublish.Branch], _ instructions: String, _ asIs: Bool) -> RemoteAction.Kind
    @State private var instructions = ""
    @State private var asIs = false

    var body: some View {
        let unread = acting.contains { $0.headSha == nil }
        NavigationStack {
            Form {
                Section {
                    ForEach(items) { item in
                        LabeledContent {
                            if let note = note(item) { Text(note).font(.caption) }
                        } label: {
                            Text(item.title).lineLimit(2)
                            Text(item.subtitle).font(.caption)
                        }
                    }
                } header: {
                    Text(group?.group.name ?? "")
                } footer: {
                    Text(unread ? "The Mac hasn't read every branch yet. Try again in a moment." : footer)
                }
                Section { TextField("Instructions for Claude (optional)", text: $instructions, axis: .vertical).lineLimit(3...) }
                if offersAsIs {
                    Section { Toggle("Publish As Is", isOn: $asIs) } footer: {
                        Text("Skips removing internal references, which can stop a publish when Claude fails.")
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(startTitle) {
                        let branches = acting.map { RemoteAction.SmartPublish.Branch(target: $0.target, headSha: $0.headSha) }
                        model.queue(start(branches, instructions, asIs), on: "", title: group?.group.name ?? "")
                        dismiss()
                    }
                    .disabled(!canStart || unread)
                }
            }
        }
    }
}
