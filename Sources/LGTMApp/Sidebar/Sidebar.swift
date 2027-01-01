import SwiftUI

/// GitHub notifications on top, then suggested projects, every trial and open PR grouped by project, and the ones in none.
/// The status filter at the bottom applies to reviews and PRs; of its statuses only Unread narrows the inbox too.
struct Sidebar: View {
    @Environment(AppStore.self) private var store
    @Environment(ProjectStore.self) private var projects
    @Environment(ReviewHub.self) private var hub
    @Environment(InboxPoller.self) private var inbox
    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(ReviewActions.self) private var actions
    @Environment(\.openWindow) private var openWindow
    @Binding var selection: Set<SidebarSelection>
    let window: MainWindowState
    @AppStorage(SidebarFilter.storageKey) private var filter = SidebarFilter()
    @AppStorage("collapsedProjects") private var collapsedList = ""
    @AppStorage("collapsedGroups") private var collapsedGroupList = ""
    @AppStorage("expandedWaitingTails") private var expandedTailList = ""
    @AppStorage("showsSnoozedProjects") private var showsSnoozedProjects = false
    @AppStorage(Preferences.showsInboxKey) private var showsInbox = Preferences.defaultShowsInbox
    @AppStorage("collapsedSidebarSections") private var collapsedSectionList = ""
    @AppStorage(InboxRows.showsReadKey) private var showsReadInbox = false
    @State private var renaming: Project?
    @State private var newName = ""
    @State private var deleting: Project?
    @State private var renamingGroup: ReviewGroup?
    @FocusState private var searchFocused: Bool

    var body: some View {
        let query = hub.navigation.sidebarQuery
        let search = SidebarSearch(query)
        let full = search.apply(to: store.sidebar)
        let notified = store.inboxFolding.unreadRows
        let statuses = hub.sidebarStatuses(full, quickActions: quickActions, snoozed: store.snoozedTargets, unread: notified)
        let done = hub.doneProjects(full, quickActions: quickActions)
        // A search shows every match: nothing it finds stays folded away.
        let layout = SidebarLayout(
            full, statuses: statuses, needsUser: hub.needsUser(statuses, quickActions: quickActions), filter: filter,
            selection: kept, collapsed: search.isActive ? [] : collapsed,
            expandedTails: search.isActive ? Set(full.groups.map(\.id) + [SidebarLayout.looseKey]) : expandedTails,
            collapsedSections: search.isActive ? [] : collapsedSections,
            collapsedGroups: search.isActive ? [] : collapsedGroups, snoozedOnGroup: store.snoozedOnGroup, notified: notified,
            done: done, snoozedProjects: store.snoozedProjects, showsSnoozedProjects: showsSnoozedProjects, isSearching: search.isActive)
        let sidebar = layout.shown
        let searchedInbox = store.inboxList.filter { !search.isActive || search.matches($0) }
        let replies = store.unreadReplyInbox(store.inboxList)
        let unreadInbox = showsInbox ? searchedInbox.count { $0.unread || replies.contains($0.id) } : 0
        let keepVisible = Set(kept.compactMap(Self.inboxId)).union(replies)
        let inboxList = filter.inbox(searchedInbox, selected: keepVisible)
        let suggestions = search.isActive ? [] : projects.suggestions
        let rows = inboxRows(inboxList, unread: unreadInbox, keepVisible: keepVisible, isSearching: search.isActive)
            + suggestionRows(suggestions, in: sidebar.loose)
            + layout.rows(
                selection: kept, collapsedSections: search.isActive ? [] : collapsedSections, isSearching: search.isActive,
                notified: notified)
        GeometryReader { geometry in
            SidebarTable(
                rows: rows, selection: $selection, animates: !search.isActive, bottomInset: geometry.safeAreaInsets.bottom,
                content: { row, isSelected in AnyView(rowContent(row, isSelected: isSelected)) },
                menu: { AnyView(menu(for: $0)) },
                reselect: { inbox.markRead($0) },
                open: { openInbox($0.compactMap(Self.inboxId)) },
                setExpanded: setExpanded
            )
            .ignoresSafeArea()
        }
        .searchable(text: queryBinding, placement: .sidebar, prompt: "Search")
        .searchFocused($searchFocused)
        .onChange(of: hub.navigation.sidebarSearchRequest) { searchFocused = true }
        .overlay {
            if sidebar.groups.isEmpty && sidebar.loose.isEmpty && (search.isActive || projects.suggestions.isEmpty) && inboxList.isEmpty {
                Text(search.isActive ? "Nothing matches “\(query)”" : filter.isActive ? "Nothing matches the filter" : "No reviews")
                    .foregroundStyle(.secondary)
            }
        }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                StatusErrors()
                SidebarFilterBar(filter: $filter, counts: SidebarStatusCounts(
                    statuses.values, priorities: full.items.compactMap(\.priority), unreadInbox: unreadInbox))
            }
            .background { SidebarBottomFade() }
        }
        .onChange(of: layout.reviewOrder(selection: kept), initial: true) { _, order in hub.navigation.sidebarOrder = order }
        .sheet(item: snoozePromptBinding) { prompt in SnoozeSheet(prompt: prompt) }
        .onChange(of: selection) { old, new in
            for case .review(let target) in old.union(new) { store.markSnoozeSeen(target) }
        }
        // A new filter deselects what it hides; a row that stops matching while selected stays until you leave it.
        .onChange(of: filter) {
            let priorities = Dictionary(full.items.compactMap { item in item.priority.map { (item.target, $0) } }) { first, _ in first }
            selection = filter.matching(
                selection, statuses: statuses, priorities: priorities, notified: notified, inbox: store.inboxList, replies: replies,
                done: done)
        }
        .alert("Rename Project", isPresented: renamingBinding, presenting: renaming) { project in
            TextField("Name", text: $newName)
            Button("Rename") { projects.rename(project.id, to: newName) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename Group", isPresented: renamingGroupBinding, presenting: renamingGroup) { group in
            TextField("Name", text: $newName)
            Button("Rename") { projects.attempt { try projects.renameGroup(group.id, to: newName) } }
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

    /// The Inbox section: Claude's threads, unread ones, and the selected one so opening it doesn't move it; read ones fold
    /// below its footer. A search lists every match.
    private func inboxRows(_ items: [InboxItem], unread: Int, keepVisible: Set<InboxItem.ID>, isSearching: Bool) -> [SidebarRow] {
        guard showsInbox else { return [] }
        if store.inboxList.isEmpty && !isSearching && inbox.lastRefreshed != nil && inbox.lastError == nil {
            return [SidebarRow(content: .inboxZero)]
        }
        guard !items.isEmpty else { return [] }
        let isExpanded = !collapsedSections.contains(.inbox)
        let header = SidebarRow(
            content: .section(.inbox, count: items.count, badge: unread, badgeHelp: "\(unread) unread of \(items.count)"),
            isExpanded: isExpanded)
        if isSearching { return [header] + items.map { SidebarRow(content: .inbox($0)) } }
        guard isExpanded else { return [header] }
        let rows = InboxRows(items, selected: keepVisible, active: hub.claudeActiveInbox(items))
        let footer = SidebarRow(
            content: .inboxFooter(readCount: rows.read.count, total: store.inboxList.count), isExpanded: showsReadInbox)
        return [header] + rows.shown.map { SidebarRow(content: .inbox($0)) } + [footer]
            + (showsReadInbox ? rows.read.map { SidebarRow(content: .inbox($0)) } : [])
    }

    private func suggestionRows(_ suggestions: [ProjectSuggestion], in loose: [ProjectItem]) -> [SidebarRow] {
        guard !suggestions.isEmpty else { return [] }
        let isExpanded = !collapsedSections.contains(.suggestions)
        let header = SidebarRow(content: .section(.suggestions, count: suggestions.count, badge: 0, badgeHelp: ""), isExpanded: isExpanded)
        return [header] + (isExpanded ? suggestions.map { SidebarRow(content: .suggestion($0, titles: titles(of: $0, in: loose))) } : [])
    }

    @ViewBuilder private func rowContent(_ row: SidebarRow, isSelected: Bool) -> some View {
        SidebarIndented(row: row, setExpanded: { setExpanded(row, $0) }) {
            switch row.content {
            case .section(let key, let count, let badge, let badgeHelp):
                SidebarSectionHeader(
                    title: key.title, isExpanded: sectionExpansion(key), count: count, badge: badge, badgeHelp: badgeHelp)
            case .inbox(let item):
                InboxSidebarRow(item: item, isSelected: isSelected)
            case .inboxFooter(let readCount, let total):
                InboxFooter(readCount: readCount, total: total, showsRead: $showsReadInbox) { hub.markAllInboxDone(inbox) }
            case .inboxZero:
                InboxZeroRow()
            case .suggestion(let suggestion, let titles):
                SuggestionRow(suggestion: suggestion, titles: titles)
            case .project(let group, let tail):
                ProjectHeader(group: group, tail: tail, isSelected: isSelected)
            case .group(let group):
                ReviewGroupHeader(group: group, isExpanded: row.isExpanded ?? true, isSelected: isSelected)
            case .review(let item):
                ItemRow(item: item, isSelected: isSelected)
            case .waitingToggle(let section, let count):
                let verb = row.isExpanded == true ? "Hide" : "Show"
                SidebarFoldToggle(
                    title: "\(verb) \(count) waiting on others", help: "\(verb) items waiting on a reviewer or Claude, or snoozed",
                    expanded: row.isExpanded ?? false) { toggleTail(section) }
            case .snoozedProjects(let count):
                SidebarFoldToggle(
                    title: ProjectFold<ProjectGroup>.toggleTitle(count: count, isExpanded: showsSnoozedProjects),
                    help: "Projects put away until their snooze ends", expanded: showsSnoozedProjects) { showsSnoozedProjects.toggle() }
            }
        }
    }

    private func setExpanded(_ row: SidebarRow, _ isExpanded: Bool) {
        switch row.id {
        case .project(let id): expansion(of: id).wrappedValue = isExpanded
        case .group(let id): groupExpansion(id).wrappedValue = isExpanded
        default: break
        }
    }

    /// The rows shown for being selected, themselves or with their group.
    private var kept: Set<SidebarSelection> { store.sidebar.withGroupMembers(selection) }

    // MARK: - Context menus

    @ViewBuilder private func menu(for items: Set<SidebarSelection>) -> some View {
        let reviews = items.compactMap(Self.reviewTarget)
        let projectIds = items.compactMap(Self.projectId)
        let groups = items.compactMap(Self.groupId).compactMap(store.sidebar.reviewGroup)
        let inboxIds = items.compactMap(Self.inboxId)
        if !inboxIds.isEmpty, inboxIds.count == items.count {
            InboxActions(items: store.inboxItems(inboxIds), open: hub.navigation.openInbox)
            Divider()
            CopyMenu(targets: store.inboxItems(inboxIds).map(\.copyTarget))
        }
        let handleable = reviews.compactMap(store.handleablePR)
        if !handleable.isEmpty, handleable.count == items.count {
            let action = HandledAction(prs: handleable)
            Button(action.title, systemImage: action.symbol) { store.toggleHandled(handleable) }
            Divider()
        }
        let markable = reviews.compactMap(store.markablePR)
        if !markable.isEmpty, markable.count == items.count {
            let action = MyTurnAction(prs: markable)
            Button(action.title, systemImage: action.symbol) { store.toggleMyTurn(markable) }
            Divider()
        }
        let threads = reviews.flatMap(store.rowNotifications)
        if !threads.isEmpty, reviews.count == items.count {
            Button(threads.count == 1 ? "Mark Notification as Done" : "Mark \(threads.count) Notifications as Done", systemImage: "checkmark") {
                inbox.markDone(threads)
            }
            Divider()
        }
        if reviews.count == 1, items.count == 1, let pr = store.mergeablePR(reviews[0]) {
            Button { store.promptMerge(pr) } label: {
                Label { Text("Merge…") } icon: { Image(nsImage: Octicon.gitMerge.templateImage()) }
            }
            Divider()
        }
        if !reviews.isEmpty, reviews.count == items.count, reviews.allSatisfy(store.isPublishable) {
            Button(reviews.count == 1 ? "Publish" : "Publish \(reviews.count) Items", systemImage: "checkmark.seal") {
                window.publish(reviews, with: actions)
            }
            .disabled(actions.isPublishing(anyOf: reviews))
            if reviews.count > 1 {
                Button("Smart Publish…", systemImage: QuickAction.smartPublish.symbol) { openSmartAction(.smartPublish, on: reviews) }
                    .disabled(actions.isPublishing(anyOf: reviews))
            }
            Divider()
        }
        if reviews.count > 1, reviews.count == items.count, quickActions.deployable(reviews, in: store).count == reviews.count {
            Button("Smart Deploy…", systemImage: QuickAction.smartDeploy.symbol) { openSmartAction(.smartDeploy, on: reviews) }
            Divider()
        }
        if !reviews.isEmpty, reviews.count == items.count {
            SnoozeMenu(targets: reviews)
            let trials = reviews.compactMap(store.trial)
            if trials.count == reviews.count { PriorityMenu(trials: trials) }
            Divider()
        }
        if reviews.count == 1, let target = reviews.first {
            quickActions(for: target)
        }
        if !reviews.isEmpty && projectIds.isEmpty && groups.isEmpty {
            CopyMenu(items: reviews.compactMap(store.sidebarItem))
            Divider()
            ReviewGroupingMenu(targets: reviews)
            Divider()
            moveMenu(reviews)
            Button(reviews.count == 1 ? "New Project from Item" : "New Project from Selection") { newProject(from: reviews) }
        }
        if projectIds.count == 1, reviews.isEmpty, let project = projects.project(projectIds[0]) {
            projectMenu(project)
        }
        if groups.count == 1, items.count == 1 { groupMenu(groups[0]) }
    }

    @ViewBuilder private func groupMenu(_ group: ReviewGroup) -> some View {
        let items = store.items(of: group)
        SmartDeployGroupButton(group: group)
        SmartPublishGroupButton(group: group, progress: store.progress(of: group))
        Divider()
        SnoozeMenu(targets: items.map(\.target))
        CopyMenu(items: items)
        Divider()
        moveMenu(items.map(\.target))
        Button("Rename…") {
            newName = group.name
            renamingGroup = group
        }
        Button("Ungroup") { hub.ungroup(group, in: projects) }
    }

    /// Return or double-click: one thread opens in the window, several in the browser.
    private func openInbox(_ ids: [InboxItem.ID]) {
        if ids.count == 1 {
            hub.navigation.openInbox(ids[0])
        } else {
            store.inboxItems(ids).forEach { inbox.openInBrowser($0) }
        }
    }

    private func openSmartAction(_ action: QuickAction, on targets: [ReviewTarget]) {
        openWindow(id: SmartActionWindow.id, value: SmartActionRequest(action: action, targets: hub.navigation.inSidebarOrder(targets)))
        NSApp.activate()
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
        Button("New Thread…", systemImage: QuickAction.newThread.symbol) { openWindow.newThread(in: project.id) }
        Divider()
        Button("Rename…") {
            newName = project.name
            renaming = project
        }
        if !project.archived { SnoozeMenu(subjects: [.project(project.id)]) }
        Button(project.archived ? "Unarchive" : "Archive") { projects.setArchived(project.id, !project.archived) }
        Menu("Merge Into") {
            ForEach(store.projects.filter { $0.id != project.id && !$0.archived }.sorted { $0.name < $1.name }) { other in
                Button(other.name) {
                    projects.merge(project.id, into: other.id)
                    hub.navigation.selectedProject = other.id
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
        hub.navigation.selectedProject = id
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

    private static func groupId(_ item: SidebarSelection) -> ReviewGroup.ID? {
        if case .group(let id) = item { return id }
        return nil
    }

    private static func inboxId(_ item: SidebarSelection) -> InboxItem.ID? {
        if case .inbox(let id) = item { return id }
        return nil
    }

    // MARK: - State

    private var expandedTails: Set<String> {
        Set(expandedTailList.split(separator: "\n").map(String.init))
    }

    private func toggleTail(_ key: String) {
        var keys = expandedTails
        if keys.remove(key) == nil { keys.insert(key) }
        expandedTailList = keys.sorted().joined(separator: "\n")
    }

    private var collapsedSections: Set<SidebarSectionKey> {
        Set(collapsedSectionList.split(separator: "\n").compactMap { SidebarSectionKey(rawValue: String($0)) })
    }

    private func sectionExpansion(_ key: SidebarSectionKey) -> Binding<Bool> {
        Binding(get: { !collapsedSections.contains(key) }, set: { expanded in
            var keys = collapsedSections
            if expanded { keys.remove(key) } else { keys.insert(key) }
            collapsedSectionList = keys.map(\.rawValue).sorted().joined(separator: "\n")
        })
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

    private var collapsedGroups: Set<ReviewGroup.ID> {
        Set(collapsedGroupList.split(separator: "\n").compactMap { UUID(uuidString: String($0)) })
    }

    private func groupExpansion(_ id: ReviewGroup.ID) -> Binding<Bool> {
        Binding(get: { !collapsedGroups.contains(id) }, set: { expanded in
            var ids = collapsedGroups
            if expanded { ids.remove(id) } else { ids.insert(id) }
            collapsedGroupList = ids.map(\.uuidString).sorted().joined(separator: "\n")
        })
    }

    private var queryBinding: Binding<String> {
        Binding(get: { hub.navigation.sidebarQuery }, set: { hub.navigation.sidebarQuery = $0 })
    }

    private var renamingBinding: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private var renamingGroupBinding: Binding<Bool> {
        Binding(get: { renamingGroup != nil }, set: { if !$0 { renamingGroup = nil } })
    }

    private var deletingBinding: Binding<Bool> {
        Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
    }

    private var snoozePromptBinding: Binding<SnoozePrompt?> {
        Binding(get: { store.snoozePrompt }, set: { store.snoozePrompt = $0 })
    }
}

extension AppStore {
    /// A trial, or one of the user's draft PRs: what Publish opens or marks ready.
    func isPublishable(_ target: ReviewTarget) -> Bool {
        quickActionSubject(for: target)?.isPublishable == true
    }

    /// The sidebar row for a review, wherever it is grouped.
    func sidebarItem(_ target: ReviewTarget) -> ProjectItem? {
        if let trial = trial(target) { return .trial(trial) }
        return listedPR(target).map(ProjectItem.pullRequest)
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
        let review = model(for: target)
        if review.unreadReplyCount > 0 { return true }
        switch review.deliveryPhase {
        case .failed?, .background(.blocked?)?: return true
        default: return false
        }
    }
}
