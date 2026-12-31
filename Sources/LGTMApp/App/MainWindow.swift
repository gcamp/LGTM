import SwiftUI

/// The single LGTM window: reviews on the left, the selected diff in the middle, its files in the inspector.
struct MainWindow: View {
    static let id = "main"

    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    @Environment(InboxPoller.self) private var inbox
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(Preferences.agentAppKey) private var agentApp = AgentApp.claude
    @State private var window: MainWindowState
    @State private var shown: ShownPane?
    @State private var detailWidth: CGFloat = .infinity

    init(state: MainWindowState = MainWindowState()) {
        _window = State(initialValue: state)
    }

    var body: some View {
        @Bindable var hub = hub
        @Bindable var navigation = hub.navigation
        NavigationSplitView {
            Sidebar(selection: $navigation.selectedItems, window: window)
                .navigationSplitViewColumnWidth(min: 230, ideal: 290, max: 420)
        } detail: {
            detailAndThread
                .inspector(isPresented: inspectorBinding) {
                    inspector
                        .inspectorColumnWidth(min: 220, ideal: 290, max: 460)
                }
                .overlay(alignment: .top) { ToolbarBand() }
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .navigationTitle(AppName.display)
        .frame(minWidth: window.minWidth(hasThreadPanel: agentApp.hasThreadPanel), minHeight: 560)
        .focusedSceneValue(\.mainWindow, window)
        .onAppear {
            window.page.onEvent = { [window, hub] event in window.handle(event, hub: hub) }
            window.page.onOpenLink = { [window, hub] url, inBrowser in window.openLink(url, hub: hub, inBrowser: inBrowser) }
            window.inboxPage.onOpenLink = { url, _ in NSWorkspace.shared.open(url) }
            window.inboxPage.onEvent = { [window, store, hub] event in window.handleInbox(event, store: store, hub: hub) }
            window.reviewBrowser.onDone = inbox.doneOnPage
            if DebugEnvironment.command != nil { DebugUI.focusedWindow = window }
            hub.prefetcher.isOn = true
            hub.reviewsChanged()
        }
        .onChange(of: colorScheme, initial: true) { _, scheme in window.threadPage.follow(scheme) }
        .onChange(of: hub.navigation.targets) { hub.reviewsChanged() }
        .onChange(of: store.projects) { hub.reviewsChanged() }
        .onChange(of: store.savedGroups) { hub.reviewsChanged() }
        .onChange(of: store.localTrials) { hub.trialsChanged() }
        .onChange(of: store.inboxList.map(\.id)) { hub.reviewsChanged() }
        .onChange(of: hub.navigation.inboxOpening, initial: true) { _, opening in if let opening { show(opening.id) } }
        .onChange(of: hub.navigation.selectedInboxIDs, initial: true) { _, ids in
            inbox.hold(Set(ids))
            if ids.count == 1 { show(ids[0]) }
        }
        .onChange(of: hub.navigation.selection, initial: true) { _, target in
            markRowRead(target)
            hub.prefetcher.neighbors()
        }
        .onChange(of: hub.navigation.selectedInboxIDs.first, initial: true) { hub.prefetcher.soon() }
        .onChange(of: hub.navigation.selectedItems) { _, items in LastSelection.save(items) }
        .task(id: hub.navigation.selectedItems) { await showSelectedPane() }
        .onChange(of: store.tipWatcher.tips) { _, tips in
            for (target, tip) in tips { hub.noteTip(tip, for: target) }
        }
        .onChange(of: controlActiveState) { _, state in
            guard state == .key else { return }
            Task { await hub.refresh() }
            // Threads marked done on another device leave as soon as the user is back.
            inbox.refreshAllSoon()
        }
        .task {
            while !Task.isCancelled {
                await hub.refresh()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .confirmationDialog(
            "Mark all \(store.inboxList.count) notifications as done?", isPresented: $hub.confirmingAllInboxDone
        ) {
            Button("Mark All as Done") { inbox.markAllDone() }
        } message: {
            Text("They are marked done on GitHub too.")
        }
        .sheet(item: mergePromptBinding) { prompt in MergeSheet(prompt: prompt) }
        .modifier(PublishNoticeAlert(window: window))
    }

    private var detailAndThread: some View {
        HStack(spacing: 0) {
            detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            if window.showsThread, agentApp.hasThreadPanel, let model = pane.review {
                ThreadColumn(model: model, window: window, available: detailWidth)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { detailWidth = $0 }
    }

    @ViewBuilder private var detail: some View {
        switch pane {
        case .review(let model): ReviewDetail(model: model, window: window)
        case .thread(let item, let review): InboxPane(item: item, review: review, window: window)
        case .threads(let ids): InboxDetail(items: store.inboxItems(ids))
        case .project(let id): ProjectPage(projectId: id).id(id)
        case .group(let id): ReviewGroupPage(id: id).id(id)
        case .several(let items): SelectionSummary(selection: items)
        case .nothing where !hub.navigation.targets.isEmpty || !store.inboxList.isEmpty:
            ContentUnavailableView {
                Label { Text("Nothing selected") } icon: { GlyphImage(Octicon.gitPullRequest.symbol) }
            } description: {
                Text("Pick a review or a notification in the sidebar.")
            }
        case .nothing:
            ContentUnavailableView {
                Label { Text("Nothing to review") } icon: { GlyphImage(Octicon.gitPullRequest.symbol) }
            } description: {
                Text("Branches Claude registers for review and your GitHub drafts show up here.")
            }
        }
    }

    /// The selection's pane, or the last one for the frame in which the sidebar moves to a new selection.
    private var pane: MainPane {
        if let shown, shown.selection != hub.navigation.selectedItems { return shown.pane }
        return selectedPane
    }

    private var selectedPane: MainPane {
        if let model = hub.selectedModel { return .review(model) }
        if let item = window.shownInboxItem(hub: hub, store: store) {
            return .thread(item, review: InboxSubject(item).reviewTarget.map(hub.model(for:)))
        }
        if !hub.navigation.selectedInboxIDs.isEmpty { return .threads(hub.navigation.selectedInboxIDs) }
        if let project = hub.navigation.selectedProject { return .project(project) }
        if let group = hub.navigation.selectedGroup { return .group(group) }
        return hub.navigation.selectedItems.count > 1 ? .several(hub.navigation.selectedItems) : .nothing
    }

    /// Drawing a review takes several times as long as the sidebar, so the sidebar's change goes on screen before it.
    /// Pressing ⇧⌘D again within the frame cancels this, and only the thread the user stops on is drawn.
    private func showSelectedPane() async {
        if let shown, shown.selection != hub.navigation.selectedItems {
            try? await Task.sleep(for: .milliseconds(16))
            if Task.isCancelled { return }
        }
        shown = ShownPane(selection: hub.navigation.selectedItems, pane: selectedPane)
    }

    /// Showing a thread marks it read through the API, as its GitHub page would.
    private func show(_ id: InboxItem.ID) {
        guard let item = inbox.item(id) else { return }
        if item.unread { inbox.markRead([item]) }
        inbox.refreshAllSoon()
    }

    /// Showing a PR shows what its threads are about, so it marks them read like opening them in the Inbox.
    private func markRowRead(_ target: ReviewTarget?) {
        guard let target else { return }
        let unread = store.rowNotifications(target).filter(\.unread)
        if !unread.isEmpty { inbox.markRead(unread) }
    }

    @ViewBuilder private var inspector: some View {
        if let model = pane.review {
            if window.pane(for: model) == .conversation {
                ConversationInspector(model: model)
                    .environment(\.openURL, OpenURLAction { url in
                        window.openLink(url, hub: hub)
                        return .handled
                    })
            } else {
                FileInspector(model: model, page: window.page)
            }
        } else if case .thread(let item, _) = pane, InboxSubject(item) != .summary {
            InboxInspector(item: item, threads: hub.inboxThreads)
        } else {
            ContentUnavailableView(
                "Nothing to Inspect", systemImage: "sidebar.trailing",
                description: Text("Select a PR or trial to see its files and details."))
        }
    }

    /// Only the user opens or closes it: collapsing it as the selection changed crashed AppKit's split view.
    private var inspectorBinding: Binding<Bool> {
        Binding(get: { window.showsInspector }, set: { window.showsInspector = $0 })
    }

    private var mergePromptBinding: Binding<MergePrompt?> {
        Binding(get: { store.mergePrompt }, set: { store.mergePrompt = $0 })
    }

}

/// What a publish left to say; one Claude couldn't clean up can go out as it is.
private struct PublishNoticeAlert: ViewModifier {
    @Environment(ReviewActions.self) private var actions
    let window: MainWindowState

    func body(content: Content) -> some View {
        content.alert(window.publishNotice?.title ?? "", isPresented: isPresented, presenting: window.publishNotice) { notice in
            if notice.uncleaned.isEmpty {
                Button("OK") {}
            } else {
                Button("Try Again") { window.publish(notice.uncleaned, with: actions) }
                Button("Publish As Is") { window.publish(notice.uncleaned, asIs: true, with: actions) }
                Button("Cancel", role: .cancel) {}
            }
        } message: { notice in
            Text(notice.message)
        }
    }

    private var isPresented: Binding<Bool> {
        Binding(get: { window.publishNotice != nil }, set: { if !$0 { window.publishNotice = nil } })
    }
}

/// What the window shows beside the sidebar. It holds the review itself: the hub drops the review of a thread that left.
private enum MainPane {
    case review(ReviewModel)
    case thread(InboxItem, review: ReviewModel?)
    case threads([InboxItem.ID])
    case project(ProjectID)
    case group(ReviewGroup.ID)
    case several(Set<SidebarSelection>)
    case nothing

    var review: ReviewModel? {
        switch self {
        case .review(let model): model
        case .thread(_, let review): review
        default: nil
        }
    }
}

private struct ShownPane {
    var selection: Set<SidebarSelection>
    var pane: MainPane
}

/// Several rows selected: offer to group them.
private struct SelectionSummary: View {
    @Environment(AppStore.self) private var store
    @Environment(ProjectStore.self) private var projects
    @Environment(ReviewHub.self) private var hub
    let selection: Set<SidebarSelection>

    var body: some View {
        let items = selection.compactMap { item -> ProjectItem? in
            guard case .review(let target) = item else { return nil }
            return store.sidebarItem(target)
        }
        ContentUnavailableView {
            Label("\(items.count) items selected", systemImage: "square.stack")
        } description: {
            Text("Group the ones that ship together, or give them a project. Right-click for existing ones.")
        } actions: {
            let homes = Set(items.map { store.project(for: $0.target)?.id })
            Button("New Group from Selection") { hub.newGroup(of: items.map(\.target), in: projects) }
                .disabled(items.count < 2 || homes.count > 1)
                .help(homes.count > 1 ? ReviewGroupError.acrossProjects.description : "")
            Button("New Project from Selection") {
                let name = ProjectMembership.suggestedName(titles: items.map(\.title), sessionTitle: nil, firstPrompt: nil)
                if let id = projects.create(name: name, members: items.map(\.member)) { hub.navigation.selectedProject = id }
            }
            .disabled(items.isEmpty)
        }
    }
}
