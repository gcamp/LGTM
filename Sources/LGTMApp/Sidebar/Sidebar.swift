import SwiftUI

/// GitHub notifications on top, then suggested projects, every trial and open PR grouped by project, and the ones in none.
/// The status filter at the bottom applies to reviews and PRs; of its statuses only Unread narrows the inbox too.
struct Sidebar: View {
    @Environment(AppStore.self) private var store
    @Environment(ProjectStore.self) private var projects
    @Environment(ReviewHub.self) private var hub
    @Environment(InboxPoller.self) private var inbox
    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(PRPoller.self) private var poller
    @Environment(\.openWindow) private var openWindow
    @Binding var selection: Set<SidebarSelection>
    let window: MainWindowState
    @AppStorage(SidebarFilter.storageKey) private var filter = SidebarFilter()
    @AppStorage("collapsedProjects") private var collapsedList = ""
    @AppStorage("expandedWaitingTails") private var expandedTailList = ""
    @AppStorage(Preferences.showsInboxKey) private var showsInbox = Preferences.defaultShowsInbox
    @AppStorage("collapsedSidebarSections") private var collapsedSectionList = ""
    @AppStorage(InboxRows.showsReadKey) private var showsReadInbox = false
    @State private var groupDraft: ReviewGroupDraft?
    @State private var renaming: Project?
    @State private var newName = ""
    @State private var deleting: Project?
    @FocusState private var searchFocused: Bool
    /// The selection as of the last run loop turn. Rows kept for being selected stay until it catches up, so the List
    /// never drops a row while it is still moving the selection off it: that left the dropped row drawn over its neighbor.
    @State private var keptSelection: Set<SidebarSelection> = []

    var body: some View {
        let query = hub.sidebarQuery
        let search = SidebarSearch(query)
        let groups = projects.reviewGroups
        let full = search.apply(to: store.sidebar, reviewGroups: groups)
        let notified = store.inboxFolding.unreadRows
        let statuses = hub.sidebarStatuses(full, quickActions: quickActions, snoozed: store.snoozedTargets, unread: notified)
        // A search shows every match: nothing it finds stays folded away.
        let layout = SidebarLayout(
            full, statuses: statuses, needsUser: hub.needsUser(statuses, quickActions: quickActions), filter: filter,
            selection: kept, collapsed: search.isActive ? [] : collapsed,
            expandedTails: search.isActive ? Set(full.groups.map(\.id) + [SidebarLayout.looseKey]) : expandedTails,
            collapsedSections: search.isActive ? [] : collapsedSections, notified: notified, reviewGroups: groups)
        let sidebar = layout.shown
        let searchedInbox = store.inboxList.filter { !search.isActive || search.matches($0) }
        let replies = hub.unreadReplyInbox(store.inboxList)
        let unreadInbox = showsInbox ? searchedInbox.count { $0.unread || replies.contains($0.id) } : 0
        let keepVisible = Set(kept.compactMap(Self.inboxId)).union(replies)
        let inboxList = filter.inbox(searchedInbox, selected: keepVisible)
        List(selection: $selection) {
            // Headers are plain rows: a Section header gets macOS's own hover chevron beside ours.
            if showsInbox && !inboxList.isEmpty {
                SidebarSectionHeader(
                    title: "Inbox", isExpanded: sectionExpansion(.inbox), count: inboxList.count, badge: unreadInbox,
                    badgeHelp: "\(unreadInbox) unread of \(inboxList.count)")
                if !collapsedSections.contains(.inbox) || search.isActive {
                    // Claude's threads, unread ones, and the selected one so opening it doesn't move it; read ones fold below.
                    let rows = InboxRows(
                        inboxList, selected: keepVisible, active: hub.claudeActiveInbox(inboxList))
                    let (top, read) = search.isActive ? (inboxList, []) : (rows.shown, rows.read)
                    ForEach(top) { item in
                        InboxSidebarRow(item: item, isSelected: selection.contains(.inbox(item.id))).tag(SidebarSelection.inbox(item.id))
                    }
                    if !search.isActive {
                        InboxFooter(readCount: read.count, total: store.inboxList.count, showsRead: $showsReadInbox) {
                            hub.confirmingAllInboxDone = true
                        }
                    }
                    if showsReadInbox {
                        ForEach(read) { item in
                            InboxSidebarRow(item: item, isSelected: selection.contains(.inbox(item.id))).tag(SidebarSelection.inbox(item.id))
                        }
                    }
                }
            }
            if showsInbox && store.inboxList.isEmpty && !search.isActive && inbox.lastRefreshed != nil && inbox.lastError == nil {
                InboxZeroRow()
            }
            let suggestions = search.isActive ? [] : projects.suggestions
            if !suggestions.isEmpty {
                SidebarSectionHeader(
                    title: "Suggested Projects", isExpanded: sectionExpansion(.suggestions), count: suggestions.count)
                if !collapsedSections.contains(.suggestions) {
                    ForEach(suggestions) { suggestion in
                        SuggestionRow(suggestion: suggestion, titles: titles(of: suggestion, in: sidebar.loose))
                    }
                }
            }
            if !layout.groups.isEmpty {
                SidebarSectionHeader(
                    title: "Projects", isExpanded: sectionExpansion(.projects), count: layout.groups.count,
                    badge: collapsedSections.contains(.projects) ? notifiedCount(sidebar.groups.flatMap(\.items), notified) : 0,
                    badgeHelp: "PRs with unread notifications")
                if !layout.groups.isEmpty && (!collapsedSections.contains(.projects) || search.isActive) {
                    ForEach(layout.groups) { section in
                        if let group = section.group {
                            DisclosureGroup(isExpanded: search.isActive ? .constant(true) : expansion(of: group.id)) {
                                rows(section)
                            } label: {
                                ProjectHeader(group: group, tail: section.tail, isSelected: selection.contains(.project(group.id)))
                                    .tag(SidebarSelection.project(group.id))
                            }
                        }
                    }
                }
            }
            if let loose = layout.loose {
                SidebarSectionHeader(
                    title: "PRs", isExpanded: sectionExpansion(.prs), count: loose.tail.actionable.count,
                    badge: loose.isCollapsed ? notifiedCount(sidebar.loose, notified) : 0,
                    badgeHelp: "PRs with unread notifications")
                if !loose.isCollapsed { rows(loose) }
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
        .searchable(text: queryBinding, placement: .sidebar, prompt: "Search")
        .searchFocused($searchFocused)
        .onChange(of: hub.sidebarSearchRequest) { searchFocused = true }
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
        }
        .onChange(of: layout.reviewOrder(selection: kept), initial: true) { _, order in hub.sidebarOrder = order }
        .sheet(item: $groupDraft) { draft in
            ReviewGroupEditor(draft) { updated in
                if !projects.changeGroup(draft.original, to: updated), projects.lastError == nil {
                    projects.lastError = "The group changed. Reopen it and try again."
                }
            }
            .frame(width: 480, height: 500)
        }
        .sheet(item: snoozePromptBinding) { prompt in SnoozeSheet(prompt: prompt) }
        .task(id: selection) { keptSelection = selection }
        .onChange(of: selection) { old, new in
            for case .review(let target) in old.union(new) { store.markSnoozeSeen(target) }
        }
        // A new filter deselects what it hides; a row that stops matching while selected stays until you leave it.
        .onChange(of: filter) {
            let priorities = Dictionary(full.items.compactMap { item in item.priority.map { (item.target, $0) } }) { first, _ in first }
            selection = filter.matching(
                selection, statuses: statuses, priorities: priorities, notified: notified, inbox: store.inboxList, replies: replies)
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
    /// A project's rows sit one step further in than the disclosure gives them, so they read as its children.
    @ViewBuilder private func rows(_ section: SidebarLayout.Section) -> some View {
        let tail = section.tail
        let indent: CGFloat = section.group == nil ? 0 : 10
        ForEach(tail.actionable) { item in
            ItemRow(item: item, isSelected: selection.contains(.review(item.target)))
                .padding(.leading, indent).tag(SidebarSelection.review(item.target))
        }
        let expanded = section.isTailExpanded
        let hidden = tail.hiddenCount(expanded: expanded, selection: kept)
        if !tail.waiting.isEmpty && (expanded || hidden > 0) {
            WaitingTailToggle(count: expanded ? tail.waiting.count : hidden, expanded: expanded) { toggleTail(section.id) }
                .padding(.leading, indent)
        }
        ForEach(tail.shownWaiting(expanded: expanded, selection: kept)) { item in
            ItemRow(item: item, isSelected: selection.contains(.review(item.target)))
                .padding(.leading, indent).tag(SidebarSelection.review(item.target))
        }
    }

    /// The rows shown for being selected: the selection, and for one more turn what it just left.
    private var kept: Set<SidebarSelection> { keptSelection.union(selection) }

    // MARK: - Context menus

    @ViewBuilder private func menu(for items: Set<SidebarSelection>) -> some View {
        let reviews = items.compactMap(Self.reviewTarget)
        let projectIds = items.compactMap(Self.projectId)
        let inboxIds = items.compactMap(Self.inboxId)
        if !inboxIds.isEmpty, inboxIds.count == items.count {
            InboxActions(items: store.inboxItems(inboxIds), open: hub.openInbox)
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
                window.publish(reviews, hub: hub, poller: poller)
            }
            .disabled(!hub.publishing.isDisjoint(with: reviews))
            if reviews.count > 1 {
                Button("Smart Publish…", systemImage: QuickAction.smartPublish.symbol) { smartPublish(reviews) }
                    .disabled(!hub.publishing.isDisjoint(with: reviews))
            }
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
        if !reviews.isEmpty && projectIds.isEmpty {
            CopyMenu(items: reviews.compactMap(store.sidebarItem))
            Divider()
            groupMenu(reviews.compactMap(store.sidebarItem))
            moveMenu(reviews)
            Button(reviews.count == 1 ? "New Project from Item" : "New Project from Selection") { newProject(from: reviews) }
        }
        if projectIds.count == 1, reviews.isEmpty, let project = projects.project(projectIds[0]) {
            projectMenu(project)
        }
    }

    @ViewBuilder private func groupMenu(_ items: [ProjectItem]) -> some View {
        let keys = Set(items.map { $0.member.key })
        let groups = projects.reviewGroups.filter { !keys.isDisjoint(with: $0.members) }
        let scope = items.first.flatMap { store.project(for: $0.target)?.id }
        let available = projects.reviewGroups.filter { $0.projectID == scope }
        if !items.allSatisfy({ store.project(for: $0.target)?.id == scope }) {
            Button("New Group…") {}.disabled(true)
        } else if groups.isEmpty {
            Button("New Group…", systemImage: "link.badge.plus") { editGroup(nil, items: items) }
            if !available.isEmpty {
                Menu("Add to Group") {
                    ForEach(available) { group in
                        Button(group.name) {
                            var updated = group
                            updated.members += items.map { $0.member.key }
                            if !projects.changeGroup(group, to: updated), projects.lastError == nil {
                                projects.lastError = "The group changed. Try again."
                            }
                        }
                    }
                }
            }
        } else if groups.count == 1, let group = groups.first, keys.isSubset(of: group.members) {
            let targets = store.sidebar.items.filter { group.members.contains($0.member.key) }.map(\.target)
            Menu(group.name, systemImage: "link") {
                Button("Edit Group…") { editGroup(group, items: items) }
                Button("Select Group (\(targets.count))") { selection = Set(targets.map(SidebarSelection.review)) }
                Button("Smart Publish Group…", systemImage: QuickAction.smartPublish.symbol) {
                    smartPublish(targets, group: group)
                }
                .disabled(targets.count != group.members.count || targets.count < 2 ||
                          !targets.allSatisfy(store.isPublishable) || !hub.publishing.isDisjoint(with: targets))
            }
        }
    }

    private func editGroup(_ group: ReviewGroup?, items: [ProjectItem]) {
        let scope = items.first.flatMap { store.project(for: $0.target)?.id }
        let choices = store.sidebar.items.filter { store.project(for: $0.target)?.id == scope }.map { item in
            ReviewGroupDraft.Choice(id: item.member.key, title: item.title, subtitle: item.reference ?? item.branch)
        }
        groupDraft = ReviewGroupDraft(original: group, projectID: scope, selected: items.map { $0.member.key },
                                      choices: choices, groups: projects.reviewGroups)
    }

    /// Return or double-click: one thread opens in the window, several in the browser.
    private func openInbox(_ ids: [InboxItem.ID]) {
        if ids.count == 1 {
            hub.openInbox(ids[0])
        } else {
            store.inboxItems(ids).forEach { inbox.openInBrowser($0) }
        }
    }

    private func smartPublish(_ targets: [ReviewTarget], group: ReviewGroup? = nil) {
        openWindow(id: SmartPublishWindow.id, value: SmartPublishRequest(targets: hub.inSidebarOrder(targets), group: group))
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

    /// Rows in a collapsed section with an unread notification, for its header's badge.
    private func notifiedCount(_ items: [ProjectItem], _ notified: Set<ReviewTarget>) -> Int {
        items.filter { notified.contains($0.target) }.count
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

    private var queryBinding: Binding<String> {
        Binding(get: { hub.sidebarQuery }, set: { hub.sidebarQuery = $0 })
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
    /// A trial, or one of the user's draft PRs: what Publish opens or marks ready.
    func isPublishable(_ target: ReviewTarget) -> Bool {
        if case .trial = target { return sidebarItem(target) != nil }
        return listedPR(target)?.isDraft == true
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
