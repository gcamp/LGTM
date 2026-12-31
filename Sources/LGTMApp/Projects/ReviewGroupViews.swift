import SwiftUI

/// A group's sidebar row: its name and how far it is from shipping. Its reviews are the rows under it.
struct ReviewGroupHeader: View {
    static let symbol = "shippingbox"

    @Environment(AppStore.self) private var store
    let group: ReviewGroup
    var isExpanded = true
    var isSelected = false
    @State private var isHovered = false

    var body: some View {
        let progress = store.progress(of: group)
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: Self.symbol)
                .foregroundStyle(isSelected ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(group.name).fontWeight(.medium).lineLimit(1)
                ShipProgressLabel(progress: progress).font(.caption)
            }
            Spacer(minLength: 4)
            HStack(spacing: 6) {
                SmartDeployGroupButton(group: group)
                SmartPublishGroupButton(group: group, progress: progress)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .revealed(isHovered && progress.canPublish)
            if !isExpanded {
                let unread = store.items(of: group).contains { store.rowNotifications($0.target).contains(where: \.unread) }
                SidebarCountBadge(count: progress.total, unread: unread)
                    .help(unread ? "Unread GitHub notifications" : "\(progress.total) reviews")
            }
        }
        .padding(.vertical, 3)
        .onHover { isHovered = $0 }
    }
}

struct ShipProgressLabel: View {
    let progress: ShipProgress

    var body: some View {
        Text(progress.label)
            .foregroundStyle(.status(progress.isReady ? .statusGreen : .secondary))
            .lineLimit(1)
    }
}

/// Opens Smart Publish on the group: what isn't out yet is published, then every PR links the others.
struct SmartPublishGroupButton: View {
    @Environment(AppStore.self) private var store
    @Environment(ReviewActions.self) private var actions
    @Environment(\.openWindow) private var openWindow
    let group: ReviewGroup
    let progress: ShipProgress

    var body: some View {
        Button(progress.publishTitle, systemImage: QuickAction.smartPublish.symbol) {
            openWindow(id: SmartActionWindow.id, value: SmartActionRequest(action: .smartPublish, group: group.id))
            NSApp.activate()
        }
        .disabled(!progress.canPublish || actions.isPublishing(anyOf: store.items(of: group).map(\.target)))
        .help(progress.publishTitle)
    }
}

/// Opens Smart Deploy on the group; there only once two of its PRs are ready to deploy.
struct SmartDeployGroupButton: View {
    @Environment(AppStore.self) private var store
    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(\.openWindow) private var openWindow
    let group: ReviewGroup

    var body: some View {
        if quickActions.deployable(store.items(of: group).map(\.target), in: store).count > 1 {
            Button("Smart Deploy…", systemImage: QuickAction.smartDeploy.symbol) {
                openWindow(id: SmartActionWindow.id, value: SmartActionRequest(action: .smartDeploy, group: group.id))
                NSApp.activate()
            }
            .help("Smart Deploy…")
        }
    }
}

/// A group's page: its name, what is left before it ships, and its reviews.
struct ReviewGroupPage: View {
    @Environment(AppStore.self) private var store
    @Environment(ProjectStore.self) private var projects
    @Environment(ReviewHub.self) private var hub
    let id: ReviewGroup.ID
    @State private var name = ""

    var body: some View {
        if let group = store.sidebar.reviewGroup(id) {
            let items = store.items(of: group)
            let progress = store.progress(of: group)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("Group name", text: $name)
                            .textFieldStyle(.plain)
                            .font(.largeTitle.weight(.semibold))
                            .onSubmit(rename)
                        HStack(spacing: 6) {
                            if let project = items.first.flatMap({ store.project(for: $0.target) }) {
                                Button(project.name, systemImage: "folder") { hub.navigation.selectedProject = project.id }
                                    .buttonStyle(.link)
                                Text("·").foregroundStyle(.secondary)
                            }
                            ShipProgressLabel(progress: progress)
                        }
                        .font(.callout)
                    }
                    HStack {
                        SmartDeployGroupButton(group: group).buttonStyle(.borderedProminent)
                        if progress.unpublished > 0 {
                            SmartPublishGroupButton(group: group, progress: progress).buttonStyle(.borderedProminent)
                        } else {
                            SmartPublishGroupButton(group: group, progress: progress)
                        }
                        Button("Ungroup") { hub.ungroup(group, in: projects) }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Ships Together").font(.title2.weight(.semibold))
                        ForEach(items) { item in
                            ReviewCard(item: item)
                                .contextMenu {
                                    QuickActionMenu(target: item.target)
                                    Divider()
                                    Button("Remove from Group") { projects.attempt { try projects.removeFromGroup([item.target]) } }
                                }
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: 900, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { name = group.name }
            .onChange(of: group.name) { _, new in name = new }
            .onDisappear(perform: rename)
        } else {
            ContentUnavailableView("No such group", systemImage: ReviewGroupHeader.symbol)
        }
    }

    private func rename() {
        guard store.savedGroups.contains(where: { $0.id == id && $0.name != name }) else { return }
        projects.attempt { try projects.renameGroup(id, to: name) }
    }
}

/// A review on a project's or group's page, which opens it.
struct ReviewCard: View {
    @Environment(ReviewHub.self) private var hub
    let item: ProjectItem

    var body: some View {
        ItemRow(item: item)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: .rect(cornerRadius: 8))
            .contentShape(.rect)
            .onTapGesture { hub.navigation.selection = item.target }
    }
}

/// Grouping commands for selected reviews.
struct ReviewGroupingMenu: View {
    @Environment(AppStore.self) private var store
    @Environment(ProjectStore.self) private var projects
    @Environment(ReviewHub.self) private var hub
    let targets: [ReviewTarget]

    var body: some View {
        let homes = Set(targets.map { store.project(for: $0)?.id })
        let current = Set(targets.map { store.reviewGroup(containing: $0)?.id })
        if targets.count > 1 {
            Button("New Group from Selection", systemImage: ReviewGroupHeader.symbol) { hub.newGroup(of: targets, in: projects) }
                .disabled(homes.count > 1)
        }
        if homes.count == 1, let home = homes.first {
            let section = store.sidebar.section(of: home)
            let groups = section.reviewGroups.filter { current != [$0.id] }
            // One review can start a group with another; several already have the command above.
            let others = targets.count == 1 && current == [nil]
                ? section.items.filter { $0.target != targets[0] && store.reviewGroup(containing: $0.target) == nil } : []
            if !groups.isEmpty || !others.isEmpty {
                Menu(others.isEmpty ? "Add to Group" : "Group With", systemImage: ReviewGroupHeader.symbol) {
                    ForEach(groups) { group in
                        Button(group.name, systemImage: ReviewGroupHeader.symbol) {
                            projects.attempt { try projects.add(targets, toGroup: group.id) }
                        }
                    }
                    if !groups.isEmpty && !others.isEmpty { Divider() }
                    ForEach(others) { other in
                        Button(other.title) { hub.newGroup(of: targets + [other.target], in: projects) }
                    }
                }
            }
        }
        if current != [nil] {
            Button("Remove from Group") { projects.attempt { try projects.removeFromGroup(targets) } }
        }
    }
}

extension ReviewHub {
    /// Selects the new group, whose page is where it gets a better name.
    func newGroup(of targets: [ReviewTarget], in projects: ProjectStore) {
        projects.attempt { navigation.selectedItems = [.group(try projects.createGroup(of: navigation.inSidebarOrder(targets)))] }
    }

    func ungroup(_ group: ReviewGroup, in projects: ProjectStore) {
        let first = store.items(of: group).first?.target
        projects.attempt {
            try projects.ungroup(group.id)
            if navigation.selectedItems.contains(.group(group.id)) { navigation.selection = first }
        }
    }
}
