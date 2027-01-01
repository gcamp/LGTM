import LGTMSync
import SwiftUI

/// The home screen: the Mac's inbox, then its sidebar grouped the same way, narrowed by status and priority.
struct IndexView: View {
    @Environment(PhoneModel.self) private var model
    @State private var query = ""
    @AppStorage("showsReadInbox") private var showsRead = false
    @AppStorage("showsInbox") private var showsInbox = true
    @AppStorage("showsSnoozedProjects") private var showsSnoozed = false
    @AppStorage("showsArchivedProjects") private var showsArchived = false
    @State private var confirmingUnpair = false
    @AppStorage("listFilter") private var filter = SidebarFilter()
    @AppStorage("sidebarSort") private var sort = SidebarSort.newest
    @AppStorage("usesProjectIDs") private var usesProjectIDs = false
    @AppStorage("collapsedSections") private var collapsedList = ""
    @AppStorage("collapsedGroups") private var collapsedGroupList = ""
    @State private var grouping: GroupingRequest?
    @State private var publishing: RemoteIndex.Group?
    @State private var deploying: RemoteIndex.Group?
    @State private var renaming: RemoteIndex.Group?
    @State private var threading: RemoteIndex.Section?
    /// The key of the trial whose row asks to confirm its discard.
    @State private var discarding: String?
    @State private var newName = ""
    @AppStorage("expandedWaitingTails") private var expandedTailList = ""
    @AppStorage("expandedSnoozedSections") private var expandedSnoozedList = ""

    private static let inboxKey = ":inbox"
    private static let suggestionsKey = ":suggestions"
    private var search: SidebarSearch { SidebarSearch(query) }
    @State private var searchCollapsed: Set<String> = []

    var body: some View {
        @Bindable var model = model
        let scope = model.index?.scoped(search: search, showsArchived: showsArchived, showsInbox: showsInbox, sort: sort)
        let shown = scope?.applying(filter, sort: sort)
        let inbox = shown?.inboxRows(searching: search.isActive)
        NavigationStack(path: $model.path) {
            List {
                if let shown {
                    if let inbox, !shown.inbox.isEmpty { inboxSection(inbox, total: shown.inbox.count) }
                    if let suggestions = shown.suggestions, !suggestions.isEmpty { suggestedProjects(suggestions) }
                    projectSections(shown.folded(filter, searching: search.isActive))
                    if shown.sections.isEmpty && shown.inbox.isEmpty && (shown.suggestions ?? []).isEmpty {
                        emptyFilter()
                    }
                } else if let error = model.refreshError {
                    ContentUnavailableView("Can't Reach the Relay", systemImage: "wifi.exclamationmark", description: Text(error))
                } else {
                    ContentUnavailableView("Waiting for the Mac", systemImage: "laptopcomputer",
                        description: Text("Nothing published yet. Keep LGTM running on the Mac with this phone paired."))
                }
            }
            .safeAreaBar(edge: .bottom) {
                if let scope { ListFilterBar(filter: $filter, sort: $sort, counts: scope.counts) }
            }
            .searchable(text: $query, prompt: "Search reviews and inbox")
            .onChange(of: model.index?.generatedAt, initial: true) { migrateProjectKeys() }
            .onChange(of: query) { searchCollapsed.removeAll() }
            .refreshable { await model.refresh() }
            .navigationTitle("LGTM")
            .toolbarTitleDisplayMode(.inlineLarge)
            .navigationSubtitle(model.index.map(syncStatus) ?? Text(""))
            .navigationDestination(for: String.self) { key in
                ReviewScreen(key: key, model: model, inboxOrder: inbox?.order(showsRead: showsRead) ?? [])
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.showsActivity = true
                    } label: {
                        Label("Activity", systemImage: model.waitingCount > 0 ? "clock.badge" : "clock")
                    }
                }
                ToolbarItemGroup(placement: .secondaryAction) {
                    Toggle("Show Inbox", isOn: $showsInbox)
                    Toggle("Show Archived Projects", isOn: $showsArchived)
                    Button("Unpair", systemImage: "iphone.slash", role: .destructive) { confirmingUnpair = true }
                }
            }
            .sheet(isPresented: $model.showsActivity) { ActivityView() }
            .sheet(item: $grouping) { request in NewGroupSheet(request: request) }
            .sheet(item: $publishing) { group in SmartPublishSheet(id: group.id) }
            .sheet(item: $deploying) { group in SmartDeploySheet(id: group.id) }
            .sheet(item: $threading) { section in NewThreadSheet(section: section) }
            .alert("Rename Group", isPresented: renamingBinding, presenting: renaming) { group in
                TextField("Name", text: $newName)
                Button("Rename") {
                    let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty { model.edit(.rename(id: group.id, name: name), title: name) }
                }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Unpair from the Mac?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) { model.unpair() }
            } message: {
                Text("The key and everything downloaded are removed. Pair again from the Mac's Settings › iPhone.")
            }
        }
    }

    private func inboxSection(_ inbox: RemoteIndex.InboxRows, total: Int) -> some View {
        Section {
            if !collapsed.contains(Self.inboxKey) {
                ForEach(inbox.shown) { inboxRow($0) }
                if !inbox.read.isEmpty {
                    Button("\(showsRead ? "Hide" : "Show") \(inbox.read.count) read") { showsRead.toggle() }
                        .font(.subheadline)
                    if showsRead { ForEach(inbox.read) { inboxRow($0) } }
                }
            }
        } header: {
            SectionHeader(title: "Inbox", count: total, ready: false, unread: inbox.shown.contains(where: \.isUnread),
                          isCollapsed: collapsed.contains(Self.inboxKey)) { toggleSection(Self.inboxKey) }
        }
        .listSectionSpacing(40)
    }

    private func suggestedProjects(_ suggestions: [RemoteIndex.Suggestion]) -> some View {
        Section {
            if !collapsed.contains(Self.suggestionsKey) {
                ForEach(suggestions) { suggestion in SuggestionRow(suggestion: suggestion) }
            }
        } header: {
            SectionHeader(title: "Suggested Projects", count: suggestions.count, ready: false, unread: false,
                          isCollapsed: collapsed.contains(Self.suggestionsKey)) { toggleSection(Self.suggestionsKey) }
        }
    }

    /// The projects, the snoozed ones behind their toggle, then the loose reviews, as on the Mac.
    @ViewBuilder private func projectSections(_ sections: (projects: RemoteIndex.SectionFold, loose: [RemoteIndex.Section])) -> some View {
        let snoozed = sections.projects.snoozed
        ForEach(sections.projects.listed) { projectSection($0) }
        if !snoozed.isEmpty {
            Section {
                DisclosureRow(
                    title: RemoteIndex.SectionFold.toggleTitle(count: snoozed.count, isExpanded: showsSnoozed), isExpanded: showsSnoozed
                ) { showsSnoozed.toggle() }
            }
            if showsSnoozed { ForEach(snoozed) { projectSection($0) } }
        }
        ForEach(sections.loose) { projectSection($0) }
    }

    private func projectSection(_ section: RemoteIndex.Section) -> some View {
        let groups = section.rows(for: filter)
        let rows = section.listRows(groups)
        return Section {
            if !collapsed.contains(section.id) {
                ForEach(rows.top) { listRow($0, in: section) }
                disclosure(rows.waiting, count: groups.waiting.count, "waiting on others", section, in: $expandedTailList)
                disclosure(rows.snoozed, count: groups.snoozed.count, "snoozed", section, in: $expandedSnoozedList)
            }
        } header: {
            SectionHeader(
                title: section.title, count: groups.visible.count,
                ready: groups.visible.contains { $0.statuses.contains(.readyToMerge) },
                unread: section.items.contains(where: \.notified), isCollapsed: collapsed.contains(section.id),
                archived: section.archived == true, done: section.isDone == true, snooze: snoozeLabel(section),
                menu: projectMenu(section)
            ) { toggleSection(section.id) }
        }
    }

    /// What holding a project's header offers; nil when there is nothing to.
    private func projectMenu(_ section: RemoteIndex.Section) -> AnyView? {
        guard section.checkouts != nil || section.canSnooze else { return nil }
        return AnyView(Group {
            if section.checkouts != nil {
                Button("New Thread…", systemImage: "square.and.pencil") { threading = section }
            }
            if section.canSnooze { snoozeMenu(section) }
        })
    }

    private func snoozeLabel(_ section: RemoteIndex.Section) -> String? {
        guard section.isSnoozed == true else { return nil }
        return section.snoozedUntil.map { "until \(SnoozeFormat.time($0, now: .now))" } ?? "until PRs merge"
    }

    @ViewBuilder private func snoozeMenu(_ section: RemoteIndex.Section) -> some View {
        Menu("Snooze", systemImage: "moon.zzz") {
            let now = Date.now
            ForEach(SnoozePreset.allCases) { preset in
                let wake = preset.date(from: now)
                Button("\(preset.title(from: now)) (\(SnoozeFormat.detail(wake, now: now)))") {
                    withAnimation { model.snooze(section, until: wake) }
                }
            }
        }
        if section.isSnoozed == true {
            Button("Unsnooze", systemImage: "bell") { withAnimation { model.snooze(section, until: nil) } }
        }
    }

    /// Under the title: the Mac and how old its index is, ticking on its own, or why the relay can't be read.
    private func syncStatus(_ index: RemoteIndex) -> Text {
        if let error = model.refreshError {
            return Text("\(Image(systemName: "exclamationmark.triangle.fill")) \(error)").foregroundStyle(.red)
        }
        if filter.isActive { return Text(filter.summary) }
        let age = Text(.currentDate, format: .reference(to: index.generatedAt, allowedFields: [.second, .minute, .hour, .day], maxFieldCount: 1))
        return Text("\(index.macName) · \(age)")
    }

    @ViewBuilder private func disclosure(
        _ rows: [RemoteIndex.Section.ListRow], count: Int, _ label: String, _ section: RemoteIndex.Section, in expandedList: Binding<String>
    ) -> some View {
        if search.isActive {
            ForEach(rows) { listRow($0, in: section) }
        } else if !rows.isEmpty {
            let expanded = Self.keys(expandedList.wrappedValue).contains(section.id)
            DisclosureRow(title: "\(expanded ? "Hide" : "Show") \(count) \(label)", isExpanded: expanded) {
                toggle(section.id, in: expandedList)
            }
            if expanded {
                ForEach(rows) { listRow($0, in: section) }
            }
        }
    }

    @ViewBuilder private func listRow(_ row: RemoteIndex.Section.ListRow, in section: RemoteIndex.Section) -> some View {
        switch row {
        case .item(let item): reviewRow(item, in: section)
        case .group(let group, let items):
            DisclosureGroup(isExpanded: groupExpansion(group.id)) {
                ForEach(items) { reviewRow($0, in: section) }
            } label: {
                if let group = section.groups?.first(where: { $0.id == group.id }) {
                    GroupRow(group: group) { groupMenu(group) }.contextMenu { groupMenu(group) }
                }
            }
        }
    }

    private func reviewRow(_ item: RemoteIndex.Item, in section: RemoteIndex.Section) -> some View {
        NavigationLink(value: item.key) { ReviewRow(item: item, filter: filter) }
            .swipeActions(edge: .trailing) { swipeActions(item) }
            .contextMenu {
                groupingMenu(item, in: section)
                if item.can.discard {
                    Section { Button("Discard…", systemImage: "trash", role: .destructive) { discarding = item.key } }
                }
            }
            .modifier(DiscardDialog(key: item.key, title: item.title, isPresented: Binding(
                get: { discarding == item.key }, set: { if !$0 { discarding = nil } })))
    }

    @ViewBuilder private func groupMenu(_ group: RemoteIndex.Group) -> some View {
        if group.canDeploy { Button("Smart Deploy…", systemImage: "paperplane") { deploying = group } }
        if let progress = group.progress {
            Button(progress.publishTitle, systemImage: "link") { publishing = group }.disabled(!progress.canPublish)
        }
        Button("Rename…", systemImage: "pencil") {
            newName = group.group.name
            renaming = group
        }
        Button("Ungroup", systemImage: "rectangle.3.group") { model.edit(.ungroup(id: group.id), title: group.group.name) }
    }

    /// Empty when the Mac's version has no groups.
    @ViewBuilder private func groupingMenu(_ item: RemoteIndex.Item, in section: RemoteIndex.Section) -> some View {
        // The filtered section lacks some of the reviews it could ship with.
        if let whole = model.index?.sections.first(where: { $0.id == section.id }), let groups = whole.groups {
            let current = whole.group(of: item)
            let others = groups.filter { $0.id != current?.id }
            if !others.isEmpty {
                Menu("Add to Group", systemImage: groupSymbol) {
                    ForEach(others) { group in
                        Button(group.group.name) { model.edit(.add(id: group.id, members: [item.target]), title: item.title) }
                    }
                }
            }
            if current == nil {
                Button("New Group…", systemImage: "plus") { grouping = GroupingRequest(item: item, section: whole) }
                    .disabled(whole.items.count < 2)
            } else {
                Button("Remove from Group", systemImage: "minus") { model.edit(.remove(members: [item.target]), title: item.title) }
            }
        }
    }

    private func groupExpansion(_ id: ReviewGroup.ID) -> Binding<Bool> {
        let key = id.uuidString
        return Binding(
            get: { search.isActive || !Self.keys(collapsedGroupList).contains(key) },
            set: { expanded in
                if !search.isActive, expanded == Self.keys(collapsedGroupList).contains(key) { toggle(key, in: $collapsedGroupList) }
            })
    }

    private var renamingBinding: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private var collapsed: Set<String> { search.isActive ? searchCollapsed : Self.keys(collapsedList) }

    /// A legacy name can refer to several projects. Give each the old state once,
    /// then let each project keep its own state across renames.
    private func migrateProjectKeys() {
        guard !usesProjectIDs, let sections = model.index?.sections,
              sections.contains(where: { $0.projectID != nil }) else { return }
        for list in [$collapsedList, $expandedTailList, $expandedSnoozedList] {
            let old = Self.keys(list.wrappedValue)
            var keys = old.subtracting(sections.filter { $0.projectID != nil }.map(\.title))
            for section in sections where old.contains(section.title) { keys.insert(section.id) }
            list.wrappedValue = keys.sorted().joined(separator: "\n")
        }
        usesProjectIDs = true
    }

    private func toggleSection(_ key: String) {
        if search.isActive {
            if searchCollapsed.remove(key) == nil { searchCollapsed.insert(key) }
        } else {
            toggle(key, in: $collapsedList)
        }
    }

    private static func keys(_ list: String) -> Set<String> {
        Set(list.split(separator: "\n").map(String.init))
    }

    /// Adds `key` to the newline-separated `list`, or takes it out.
    private func toggle(_ key: String, in list: Binding<String>) {
        var keys = Self.keys(list.wrappedValue)
        if keys.remove(key) == nil { keys.insert(key) }
        list.wrappedValue = keys.sorted().joined(separator: "\n")
    }

    private func emptyFilter() -> some View {
        ContentUnavailableView {
            Label(!search.isActive && filter == FilterPreset.unread.filter ? "All Read" : "Nothing Matches",
                  systemImage: search.isActive ? "magnifyingglass" : "line.3.horizontal.decrease.circle")
        } description: {
            if search.isActive { Text("No results for “\(query)”.") }
            else if filter.isActive { Text("No reviews match \(filter.summary).") }
            else { Text("No reviews to show.") }
        } actions: {
            if search.isActive || filter.isActive {
                Button("Show All") { query = ""; filter = SidebarFilter() }
            }
        }
        .listRowBackground(Color.clear)
    }

    @ViewBuilder private func swipeActions(_ item: RemoteIndex.Item) -> some View {
        if item.isSnoozed {
            Button("Unsnooze", systemImage: "bell") { model.queue(.unsnooze, on: item.key, title: item.title) }
        } else {
            Button("Snooze", systemImage: "moon.zzz") {
                model.queue(.snooze(until: SnoozePreset.tomorrow.date(from: .now)), on: item.key, title: item.title)
            }
            .tint(.indigo)
        }
        if let handled = item.can.handled, !handled {
            Button("Handled", systemImage: "checkmark.seal") { model.queue(.setHandled(true), on: item.key, title: item.title) }
                .tint(.green)
        } else if item.can.myTurn == true {
            Button("Not My Turn", systemImage: "hand.raised.slash") {
                model.queue(.setMyTurn(false), on: item.key, title: item.title)
            }
            .tint(.purple)
        }
        // No destructive role, which would slide the row away before the dialog is answered.
        if item.can.discard { Button("Discard…", systemImage: "trash") { discarding = item.key }.tint(.red) }
    }

    @ViewBuilder private func inboxRow(_ entry: RemoteIndex.InboxEntry) -> some View {
        let row = InboxRow(entry: entry)
            .swipeActions(edge: .trailing) {
                Button("Done", systemImage: "checkmark") { withAnimation { model.markDone(entry) } }.tint(.purple)
            }
        if let key = entry.reviewKey {
            NavigationLink(value: key) { row }
        } else if let url = entry.url {
            Link(destination: url) { row }.foregroundStyle(.primary)
        } else {
            row
        }
    }
}

/// The row that shows or hides what is folded under it.
private struct DisclosureRow: View {
    let title: String
    let isExpanded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 8) {
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.caption.weight(.semibold))
                    .frame(width: 8)
                Text(title)
                Spacer(minLength: 0)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

private struct SuggestionRow: View {
    @Environment(PhoneModel.self) private var model
    let suggestion: RemoteIndex.Suggestion
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Project name", text: $name).textFieldStyle(.roundedBorder)
            Text("\(suggestion.members.count) items from one Claude session")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Create Project") {
                    model.queue(.createProject(suggestion: suggestion.id, members: suggestion.members, name: name),
                                on: "", title: name)
                }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer()
                Button("Dismiss") { model.queue(.dismissSuggestion(id: suggestion.id), on: "", title: suggestion.name) }
            }
            .buttonStyle(.borderless)
        }
        .onAppear { if name.isEmpty { name = suggestion.name } }
    }
}

/// A section's header, which folds it. Its count is the Mac's: rows not waiting on others, blue with a bell while one
/// is unread, green with a checkmark while one is ready to merge, gray otherwise.
struct SectionHeader: View {
    let title: String
    let count: Int
    let ready: Bool
    let unread: Bool
    let isCollapsed: Bool
    var archived = false
    /// Nothing is left in it.
    var done = false
    /// When a snoozed project comes back, in place of the count.
    var snooze: String?
    /// Opens on a hold. A `contextMenu` never does on a list section's header.
    var menu: AnyView?
    let toggle: () -> Void

    var body: some View {
        Group {
            if let menu {
                Menu { menu } label: { label } primaryAction: { toggle() }
            } else {
                Button(action: toggle) { label }
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint(isCollapsed ? "Shows its rows" : "Hides its rows")
    }

    private var label: some View {
        HStack(spacing: 6) {
            if archived { Image(systemName: "archivebox").foregroundStyle(.secondary) }
            if snooze != nil { Image(systemName: "moon.zzz").foregroundStyle(.secondary) }
            Text(title)
                .font(.title3.weight(.bold))
                .foregroundStyle(snooze == nil ? Color.primary : Color.secondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if let snooze {
                Text(snooze).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else if done {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Nothing left")
            } else if unread || count > 0 {
                HStack(spacing: 3) {
                    if unread {
                        Image(systemName: "bell.fill").imageScale(.small)
                    } else if ready {
                        Image(systemName: "checkmark").imageScale(.small)
                    }
                    if count > 0 || !unread { Text("\(count)").monospacedDigit() }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(unread || ready ? Color.white : Color.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(badgeFill, in: .capsule)
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
        }
        .contentShape(.rect)
    }

    private var badgeFill: Color {
        unread ? .accentColor : ready ? .green : Color.secondary.opacity(0.2)
    }
}

/// A review: a blue dot while unread, as on the Mac, then what the Mac's row says about Claude, merging and snoozes.
struct ReviewRow: View {
    @Environment(\.colorScheme) private var scheme
    let item: RemoteIndex.Item
    let filter: SidebarFilter

    private var detail: Text {
        // The Mac includes the priority name at the start of a trial's status.
        // Keep it and the bars ahead of branch names that can take both lines.
        if let priority = item.priority {
            return Text("\(priority.bars) \(item.status ?? priority.title) · \(place)")
        }
        guard let status = item.status else { return place }
        return Text("\(place) · \(status)")
    }

    /// Its repo and number or branch, then where it sits in its stack: "2/3", as on the Mac.
    private var place: Text {
        guard let stack = item.stack else { return Text(item.subtitle) }
        return Text("\(item.subtitle) \(Image(systemName: "square.3.layers.3d")) \(stack.label)")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RowGlyph(glyph: item.glyph(for: filter, scheme: scheme), unread: item.isUnread)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).lineLimit(2)
                // One text, so a long repo wraps the status instead of cutting the PR number.
                detail
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if !item.notifications.isEmpty || item.unreadReplies > 0 || item.backFromSnooze {
                    HStack(spacing: 10) {
                        NotificationsLabel(reasons: item.notifications)
                        UnreadRepliesLabel(count: item.unreadReplies)
                        if item.backFromSnooze { BackFromSnoozeLabel() }
                    }
                    .font(.caption)
                    .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .opacity(item.isSnoozed ? 0.6 : 1)
    }
}

struct InboxRow: View {
    let entry: RemoteIndex.InboxEntry

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RowGlyph(glyph: entry.glyph, unread: entry.isUnread)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title).lineLimit(2)
                Text(entry.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if entry.claudeActive == true {
                    Label("Claude active", systemImage: "gearshape.2").font(.caption).foregroundStyle(.blue)
                }
                UnreadRepliesLabel(count: entry.unreadReplies).font(.caption)
            }
        }
    }
}

/// The unread GitHub notifications about a review, as the Mac's row shows them: the newest, then how many more.
struct NotificationsLabel: View {
    let reasons: [String]
    var showsAll = false

    var body: some View {
        if let newest = reasons.first {
            Label(showsAll || reasons.count == 1 ? reasons.joined(separator: ", ") : "\(newest) +\(reasons.count - 1)",
                  systemImage: "bell.fill")
                .labelStyle(.tight)
                .foregroundStyle(.tint)
        }
    }
}

struct BackFromSnoozeLabel: View {
    var body: some View {
        HStack(spacing: 4) {
            Circle().frame(width: 6, height: 6)
            Text("Back from snooze")
        }
        .foregroundStyle(.tint)
    }
}

/// An icon and title 4 points apart, as the row's other labels are.
struct TightLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            configuration.title
        }
    }
}

extension LabelStyle where Self == TightLabelStyle {
    static var tight: TightLabelStyle { TightLabelStyle() }
}

/// Claude's replies not read on the Mac, as its sidebar shows them.
struct UnreadRepliesLabel: View {
    let count: Int

    var body: some View {
        if count > 0 {
            HStack(spacing: 4) {
                Image(systemName: "text.bubble.fill")
                Text(count == 1 ? "1 new reply" : "\(count) new replies")
            }
            .foregroundStyle(.green)
        }
    }
}

/// Every action queued here, newest first, with where it stands.
struct ActivityView: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(model.actions) { ActionRow(action: $0, showsReview: true) }
                .overlay {
                    if model.actions.isEmpty {
                        ContentUnavailableView("Nothing Queued", systemImage: "tray", description: Text("Actions you take here show up until the Mac runs them."))
                    }
                }
                .refreshable { await model.refreshActions() }
                .navigationTitle("Activity")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Clear Finished") { model.clearFinished() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}

struct ActionRow: View {
    let action: QueuedAction
    let showsReview: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(showsReview ? "\(action.action.title) · \(action.reviewTitle)" : action.action.title)
                    .font(.subheadline)
                    .lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    private var detail: String {
        switch action.state {
        case .unsent: action.message ?? "Not sent yet"
        case .queued: "Queued, runs when the Mac is awake"
        case .done, .failed, .refused: action.message ?? action.state.rawValue.capitalized
        }
    }

    private var symbol: String {
        switch action.state {
        case .unsent: "icloud.slash"
        case .queued: "clock"
        case .done: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .refused: "hand.raised.fill"
        }
    }

    private var color: Color {
        switch action.state {
        case .unsent, .queued: .secondary
        case .done: .green
        case .failed: .red
        case .refused: .orange
        }
    }
}
