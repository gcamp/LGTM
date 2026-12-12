import SwiftUI

/// GitHub notifications on top, then suggested projects, every trial and open PR grouped by project, and the ones in none.
/// The status filter at the bottom applies to reviews and PRs only, never to the inbox.
struct Sidebar: View {
    @Environment(AppStore.self) private var store
    @Environment(ProjectStore.self) private var projects
    @Environment(ReviewHub.self) private var hub
    @Environment(InboxPoller.self) private var inbox
    @Environment(QuickActionRunner.self) private var quickActions
    @Binding var selection: Set<SidebarSelection>
    @AppStorage(SidebarFilter.storageKey) private var filter = SidebarFilter()
    @AppStorage("collapsedProjects") private var collapsedList = ""
    @AppStorage("expandedWaitingTails") private var expandedTailList = ""
    @AppStorage(Preferences.showsInboxKey) private var showsInbox = true
    @State private var renaming: Project?
    @State private var newName = ""
    @State private var deleting: Project?

    var body: some View {
        let full = store.sidebar
        let statuses = hub.sidebarStatuses(full, quickActions: quickActions, snoozed: store.snoozedTargets)
        let sidebar = filter.apply(to: full, statuses: statuses, keeping: selection)
        let needsUser = hub.needsUser(statuses, quickActions: quickActions)
        List(selection: $selection) {
            if showsInbox && !store.inbox.isEmpty {
                Section {
                    ForEach(store.inbox) { item in
                        InboxSidebarRow(item: item).tag(SidebarSelection.inbox(item.id))
                    }
                    Button {
                        hub.confirmingAllInboxDone = true
                    } label: {
                        Text("Mark all \(store.inbox.count) as done").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .padding(.vertical, 4)
                } header: {
                    HStack {
                        Text("Inbox")
                        let unread = store.unreadInbox.count
                        if unread > 0 { Text("\(unread)").monospacedDigit().help("\(unread) unread") }
                    }
                }
            }
            let suggestions = projects.suggestions
            if !suggestions.isEmpty {
                Section("Suggested Projects") {
                    ForEach(suggestions) { suggestion in
                        SuggestionRow(suggestion: suggestion, titles: titles(of: suggestion, in: sidebar.loose))
                    }
                }
            }
            if !sidebar.groups.isEmpty {
                Section("Projects") {
                    ForEach(sidebar.groups) { group in
                        let tail = SidebarTail(group.items, statuses: statuses, needsUser: needsUser, filtering: filter.isActive)
                        DisclosureGroup(isExpanded: expansion(of: group.id)) {
                            rows(tail, key: group.id)
                        } label: {
                            ProjectHeader(group: group, tail: tail).tag(SidebarSelection.project(group.id))
                        }
                    }
                }
            }
            if !sidebar.loose.isEmpty {
                Section("PRs") {
                    rows(SidebarTail(sidebar.loose, statuses: statuses, needsUser: needsUser, filtering: filter.isActive), key: Self.looseKey)
                }
            }
            let archived = store.projects.filter(\.archived).count
            if archived > 0 {
                Button(store.showsArchivedProjects ? "Hide Archived Projects" : "Show \(archived) Archived") {
                    store.showsArchivedProjects.toggle()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
        .contextMenu(forSelectionType: SidebarSelection.self) { items in
            menu(for: items)
        } primaryAction: { items in
            openInbox(items.compactMap(Self.inboxId))
        }
        .overlay {
            if sidebar.groups.isEmpty && sidebar.loose.isEmpty && projects.suggestions.isEmpty && store.inbox.isEmpty {
                Text(filter.isActive ? "Nothing matches the filter" : "No reviews").foregroundStyle(.secondary)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            SidebarFilterBar(filter: $filter, counts: SidebarStatusCounts(statuses.values))
        }
        .sheet(item: snoozePromptBinding) { prompt in SnoozeSheet(prompt: prompt) }
        .onChange(of: selection) { old, new in
            for case .review(let target) in old.union(new) { store.markSnoozeSeen(target) }
        }
        .alert("Rename Project", isPresented: renamingBinding, presenting: renaming) { project in
            TextField("Name", text: $newName)
            Button("Rename") { projects.rename(project.id, to: newName) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Delete “\(deleting?.name ?? "")”?", isPresented: deletingBinding, presenting: deleting
        ) { project in
            Button("Delete Project", role: .destructive) { projects.delete(project.id) }
        } message: { _ in
            Text("Its notes are deleted. Its branches and PRs stay as they are and move to PRs.")
        }
    }

    /// A group's items the user can act on, then the toggle for those waiting on others and, when expanded, them.
    @ViewBuilder private func rows(_ tail: SidebarTail, key: String) -> some View {
        ForEach(tail.actionable) { item in
            ItemRow(item: item).tag(SidebarSelection.review(item.target))
        }
        let expanded = expandedTails.contains(key)
        let hidden = tail.hiddenCount(expanded: expanded, selection: selection)
        if expanded || hidden > 0 {
            WaitingTailToggle(count: expanded ? tail.waiting.count : hidden, expanded: expanded) { toggleTail(key) }
        }
        ForEach(tail.shownWaiting(expanded: expanded, selection: selection)) { item in
            ItemRow(item: item).tag(SidebarSelection.review(item.target))
        }
    }

    // MARK: - Context menus

    @ViewBuilder private func menu(for items: Set<SidebarSelection>) -> some View {
        let reviews = items.compactMap(Self.reviewTarget)
        let projectIds = items.compactMap(Self.projectId)
        let inboxIds = items.compactMap(Self.inboxId)
        if !inboxIds.isEmpty, inboxIds.count == items.count {
            InboxActions(items: store.inboxItems(inboxIds), open: hub.openInbox)
        }
        let handleable = reviews.compactMap(store.handleablePR)
        if !handleable.isEmpty, handleable.count == items.count {
            let action = HandledAction(prs: handleable)
            Button(action.title, systemImage: action.symbol) { store.toggleHandled(handleable) }
            Divider()
        }
        if reviews.count == 1, items.count == 1, let pr = store.mergeablePR(reviews[0]) {
            Button("Merge…", systemImage: "arrow.triangle.merge") { store.promptMerge(pr) }
            Divider()
        }
        if !reviews.isEmpty, reviews.count == items.count {
            SnoozeMenu(targets: reviews)
            Divider()
        }
        if reviews.count == 1, let target = reviews.first {
            quickActions(for: target)
        }
        if !reviews.isEmpty && projectIds.isEmpty {
            moveMenu(reviews)
            Button(reviews.count == 1 ? "New Project from Item" : "New Project from Selection") { newProject(from: reviews) }
        }
        if projectIds.count == 1, reviews.isEmpty, let project = projects.project(projectIds[0]) {
            projectMenu(project)
        }
    }

    /// Return or double-click: one thread opens in the window, several in the browser.
    private func openInbox(_ ids: [InboxItem.ID]) {
        if ids.count == 1 {
            hub.openInbox(ids[0])
        } else {
            store.inboxItems(ids).forEach { inbox.openInBrowser($0) }
        }
    }

    @ViewBuilder private func quickActions(for target: ReviewTarget) -> some View {
        QuickActionMenu(target: target)
        Divider()
    }

    @ViewBuilder private func moveMenu(_ targets: [ReviewTarget]) -> some View {
        let current = Set(targets.compactMap { store.project(for: $0)?.id })
        Menu("Move to Project") {
            ForEach(store.projects.filter { !$0.archived }.sorted { $0.name < $1.name }) { project in
                Button(project.name) { projects.move(members(targets), to: project.id) }
                    .disabled(current == [project.id])
            }
            Divider()
            Button("No Project") { projects.move(members(targets), to: nil) }
                .disabled(current.isEmpty)
        }
    }

    @ViewBuilder private func projectMenu(_ project: Project) -> some View {
        Button("Rename…") {
            newName = project.name
            renaming = project
        }
        Button(project.archived ? "Unarchive" : "Archive") { projects.setArchived(project.id, !project.archived) }
        Menu("Merge Into") {
            ForEach(store.projects.filter { $0.id != project.id && !$0.archived }.sorted { $0.name < $1.name }) { other in
                Button(other.name) {
                    projects.merge(project.id, into: other.id)
                    hub.selectedProject = other.id
                }
            }
        }
        Divider()
        Button("Delete…", role: .destructive) { deleting = project }
    }

    private func newProject(from targets: [ReviewTarget]) {
        let titles = targets.compactMap { target in store.sidebarItem(target)?.title }
        let name = ProjectMembership.suggestedName(titles: titles, sessionTitle: nil, firstPrompt: nil)
        guard let id = projects.create(name: name, members: members(targets)) else { return }
        hub.selectedProject = id
    }

    private func members(_ targets: [ReviewTarget]) -> [ProjectMember] {
        targets.compactMap { store.sidebarItem($0)?.member }
    }

    private func titles(of suggestion: ProjectSuggestion, in loose: [ProjectItem]) -> [String] {
        let members = Set(suggestion.members)
        return loose.filter { members.contains($0.member) }.map(\.title)
    }

    private static func reviewTarget(_ item: SidebarSelection) -> ReviewTarget? {
        if case .review(let target) = item { return target }
        return nil
    }

    private static func projectId(_ item: SidebarSelection) -> ProjectID? {
        if case .project(let id) = item { return id }
        return nil
    }

    private static func inboxId(_ item: SidebarSelection) -> InboxItem.ID? {
        if case .inbox(let id) = item { return id }
        return nil
    }

    // MARK: - State

    /// The "PRs" group's key among project ids for the expanded tails.
    private static let looseKey = "prs"

    private var expandedTails: Set<String> {
        Set(expandedTailList.split(separator: "\n").map(String.init))
    }

    private func toggleTail(_ key: String) {
        var keys = expandedTails
        if keys.remove(key) == nil { keys.insert(key) }
        expandedTailList = keys.sorted().joined(separator: "\n")
    }

    private var collapsed: Set<ProjectID> {
        Set(collapsedList.split(separator: "\n").map(String.init))
    }

    private func expansion(of id: ProjectID) -> Binding<Bool> {
        Binding(get: { !collapsed.contains(id) }, set: { expanded in
            var ids = collapsed
            if expanded { ids.remove(id) } else { ids.insert(id) }
            collapsedList = ids.sorted().joined(separator: "\n")
        })
    }

    private var renamingBinding: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private var deletingBinding: Binding<Bool> {
        Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
    }

    private var snoozePromptBinding: Binding<SnoozePrompt?> {
        Binding(get: { store.snoozePrompt }, set: { store.snoozePrompt = $0 })
    }
}

extension AppStore {
    /// The sidebar row for a review, wherever it is grouped.
    func sidebarItem(_ target: ReviewTarget) -> ProjectItem? {
        if case .trial(let id) = target, let trial = localTrials.first(where: { $0.id == id }) { return .trial(trial) }
        if case .pullRequest(let repo, let number) = target,
           let pr = remotePRs.first(where: { $0.repo == repo && $0.number == number }) {
            return .pullRequest(pr)
        }
        return nil
    }
}

/// A project's row: name, whether it has notes, how many items the user can act on and whether any needs them.
private struct ProjectHeader: View {
    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    @Environment(ProjectStore.self) private var projects
    let group: ProjectGroup
    let tail: SidebarTail

    var body: some View {
        let hasNotes = projects.projectsWithNotes.contains(group.id)
        HStack(spacing: 6) {
            Image(systemName: group.project.archived ? "archivebox" : "folder")
                .foregroundStyle(.secondary)
            Text(group.project.name)
                .fontWeight(.semibold)
                .lineLimit(1)
            if hasNotes {
                Image(systemName: "note.text")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if hub.needsAttention(tail.actionable.filter { !store.isSnoozed($0.target) }) {
                Circle().fill(.orange).frame(width: 7, height: 7)
                    .help("Something here needs you")
            }
            if !tail.actionable.isEmpty {
                Text("\(tail.actionable.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help(tail.waiting.isEmpty ? "" : "\(tail.waiting.count) more waiting on others")
            }
        }
        .help(hasNotes ? "Click to see notes" : "")
    }
}

extension ReviewHub {
    /// A PR that needs the user, or a trial or draft they haven't reviewed or that has new commits.
    func needsAttention(_ items: [ProjectItem]) -> Bool {
        items.contains { item in
            if case .pullRequest(let pr) = item, pr.section != .draft { return pr.needsAttention }
            return status(for: item.target) != .waiting
        }
    }
}

extension ReviewHub {
    /// Waiting items that still want a look: Claude replied, got stuck, or the review never reached it.
    func needsUser(_ statuses: [ReviewTarget: Set<SidebarStatus>], quickActions: QuickActionRunner) -> Set<ReviewTarget> {
        var result: Set<ReviewTarget> = []
        for (target, set) in statuses where SidebarTail.isWaiting(set) && needsUser(target, quickActions: quickActions) {
            result.insert(target)
        }
        return result
    }

    private func needsUser(_ target: ReviewTarget, quickActions: QuickActionRunner) -> Bool {
        if quickActions.activeRun(for: target)?.phase == .blocked { return true }
        switch model(for: target).deliveryPhase {
        case .replied?, .failed?, .background(.blocked?)?: return true
        default: return false
        }
    }
}

/// The full-width row that shows or hides a group's items waiting on others; quieter than "Mark all as done".
private struct WaitingTailToggle: View {
    let count: Int
    let expanded: Bool
    let toggle: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 14)
                Text("\(expanded ? "Hide" : "Show") \(count) waiting on others")
                Spacer(minLength: 0)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .contentShape(.rect)
            .background(.primary.opacity(isHovered ? 0.09 : 0.045), in: .rect(cornerRadius: 6))
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(expanded ? "Hide items waiting on a reviewer or Claude, or snoozed" : "Show items waiting on a reviewer or Claude, or snoozed")
    }
}

/// A session's loose items offered as a project, with a name the user can change before accepting.
private struct SuggestionRow: View {
    @Environment(ProjectStore.self) private var projects
    @Environment(ReviewHub.self) private var hub
    let suggestion: ProjectSuggestion
    let titles: [String]
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField("Project name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(accept)
            Text("\(suggestion.members.count) items from one Claude session")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(titles.joined(separator: "\n"))
            HStack {
                Button("Create Project", action: accept)
                Button("Dismiss") { projects.dismiss(suggestion) }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 3)
        .onAppear { if name.isEmpty { name = suggestion.name } }
    }

    private func accept() {
        guard let id = projects.accept(suggestion, name: name) else { return }
        hub.selectedProject = id
    }
}

/// A trial or PR: title, where it lives, and where its review stands.
struct ItemRow: View {
    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    @Environment(QuickActionRunner.self) private var quickActions
    let item: ProjectItem
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            let glyph = snooze == nil ? Glyph(item: item) : .snoozed
            Image(systemName: glyph.symbol)
                .foregroundStyle(glyph.color)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    Text(location)
                    Text("·")
                    Text(branch).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(item.date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let run = quickActions.activeRun(for: item.target) { RunningLabel(run: run) }
                HStack(spacing: 8) {
                    if let snooze {
                        SnoozeStatusLabel(
                            record: snooze, hasActivity: store.hasActivityWhileSnoozed(item.target), detail: sectionTitle)
                    } else {
                        statusLabel
                    }
                    if store.isBackFromSnooze(item.target) { BackFromSnoozeLabel() }
                    let model = hub.model(for: item.target)
                    if let phase = model.deliveryPhase { DeliveryLabel(phase: phase) }
                    let pending = model.pendingCount
                    if pending > 0 {
                        Label(pending == 1 ? "1 pending" : "\(pending) pending", systemImage: "text.bubble")
                            .foregroundStyle(.orange)
                            .help("Comments and replies not sent to Claude yet")
                    }
                }
                .font(.caption)
            }
            if let pr = store.handleablePR(item.target) {
                let action = HandledAction(prs: [pr])
                Button(action.title, systemImage: action.symbol) { store.toggleHandled([pr]) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(action.title)
                    .revealed(isHovered)
            }
            SnoozeHoverButton(target: item.target, isHovered: isHovered)
        }
        .padding(.vertical, 3)
        .opacity(isHandled ? 0.6 : snooze != nil ? 0.7 : 1)
        .onHover { isHovered = $0 }
    }

    private var location: String {
        switch item {
        case .trial(let trial): URL(fileURLWithPath: trial.repoPath).lastPathComponent
        case .pullRequest(let pr): "\(pr.shortRepo)#\(pr.number)"
        }
    }

    private var branch: String {
        switch item {
        case .trial(let trial): trial.branch
        case .pullRequest(let pr): pr.headRef
        }
    }

    private var snooze: SnoozeRecord? { store.snooze(for: item.target) }

    private var sectionTitle: String? {
        if case .pullRequest(let pr) = item, pr.section != .draft { return pr.section.title }
        return nil
    }

    private var isHandled: Bool {
        if case .pullRequest(let pr) = item { return pr.handled }
        return false
    }

    @ViewBuilder private var statusLabel: some View {
        if case .pullRequest(let pr) = item, pr.section != .draft {
            HStack(spacing: 4) {
                Text(pr.handled ? "\(pr.section.title), handled" : pr.section.title)
                    .foregroundStyle(pr.needsAttention ? Glyph(section: pr.section).color : .secondary)
                if pr.hasConflicts {
                    Image(systemName: "arrow.triangle.merge").foregroundStyle(.orange).help("Merge conflicts")
                }
            }
        } else {
            switch hub.status(for: item.target) {
            case .unreviewed:
                Label("Not reviewed", systemImage: "circle.dashed").foregroundStyle(.secondary)
            case .waiting:
                Label("Waiting on Claude", systemImage: "hourglass").foregroundStyle(.blue)
            case .newCommits:
                Label("New commits", systemImage: "arrow.triangle.branch").foregroundStyle(.green)
            }
        }
    }
}

/// A quick action still running on the item, e.g. "Fixing CI…".
private struct RunningLabel: View {
    let run: QuickActionRun

    var body: some View {
        HStack(spacing: 5) {
            if run.phase == .blocked {
                Image(systemName: "exclamationmark.bubble.fill")
            } else {
                ProgressView().controlSize(.mini)
            }
            Text(run.phase == .blocked ? "\(run.action.title) needs input" : run.action.runningLabel)
        }
        .font(.caption)
        .foregroundStyle(run.phase == .blocked ? .orange : .blue)
    }
}

/// The sidebar's short form of the review's delivery banner.
private struct DeliveryLabel: View {
    let phase: DeliveryPhase

    var body: some View {
        switch phase {
        case .sending:
            Label("Sending…", systemImage: "paperplane").foregroundStyle(.blue)
        case .live:
            Label("Sent", systemImage: "paperplane.fill").foregroundStyle(.blue)
        case .background(let state):
            switch state {
            case nil, .working?: Label("Claude working", systemImage: "gearshape.2").foregroundStyle(.blue)
            case .blocked?: Label("Needs input", systemImage: "exclamationmark.bubble").foregroundStyle(.orange)
            case .idle?: Label("Claude done", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            case .gone?: Label("Session ended", systemImage: "stop.circle").foregroundStyle(.secondary)
            }
        case .replied:
            Label("Claude replied", systemImage: "text.bubble.fill").foregroundStyle(.green)
        case .failed:
            Label("Not delivered", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }
}
