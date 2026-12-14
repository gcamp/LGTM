import SwiftUI

/// The single LGTM window: reviews on the left, the selected diff in the middle, its files in the inspector.
struct MainWindow: View {
    static let id = "main"

    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    @Environment(InboxPoller.self) private var inbox
    @Environment(\.openURL) private var openURL
    @Environment(\.controlActiveState) private var controlActiveState
    @AppStorage(Preferences.inboxViewModeKey) private var inboxMode = InboxViewMode.native
    @State private var window: MainWindowState
    @State private var inspectorHeld = false

    init(state: MainWindowState = MainWindowState()) {
        _window = State(initialValue: state)
    }

    var body: some View {
        @Bindable var hub = hub
        NavigationSplitView {
            Sidebar(selection: $hub.selectedItems)
                .navigationSplitViewColumnWidth(min: 230, ideal: 290, max: 420)
        } detail: {
            detail
                .inspector(isPresented: inspectorBinding) {
                    inspector
                        .inspectorColumnWidth(min: 220, ideal: 290, max: 460)
                }
                .task(id: isInspectable) { await holdInspector(isInspectable) }
        }
        .navigationTitle(AppName.display)
        .frame(minWidth: 1000, minHeight: 560)
        .focusedSceneValue(\.mainWindow, window)
        .onAppear {
            window.page.onEvent = { [window, hub] event in window.handle(event, hub: hub) }
            window.page.onOpenLink = { [window, hub] url, inBrowser in window.openLink(url, hub: hub, inBrowser: inBrowser) }
            window.inboxBrowser.onDone = inbox.doneOnPage
            window.inboxPage.onOpenLink = { [window] url, inBrowser in window.openInboxLink(url, inBrowser: inBrowser) }
            window.inboxPage.onEvent = { [window, store] event in window.handleInbox(event, store: store) }
            window.reviewBrowser.onDone = inbox.doneOnPage
            window.inboxThreads.pullRequestConversation = { [hub] ref in
                hub.model(for: .pullRequest(repo: ref.repo, number: ref.number)).conversation
            }
            hub.reviewsChanged()
        }
        .onChange(of: hub.targets) { hub.reviewsChanged() }
        .onChange(of: store.projects) { hub.reviewsChanged() }
        .onChange(of: store.inboxList.map(\.id)) { hub.reviewsChanged() }
        .onChange(of: hub.inboxOpening, initial: true) { _, opening in show(opening) }
        .onChange(of: hub.selectedInboxIDs, initial: true) { _, ids in inbox.hold(Set(ids)) }
        .onChange(of: hub.selection, initial: true) { _, target in
            markRowRead(target)
            hub.prefetchNeighbors()
        }
        .onChange(of: InboxPrefetchKey(threads: store.inboxList.compactMap(\.detailsKey), selected: hub.selectedInboxIDs.first), initial: true) {
            _, key in window.inboxThreads.prefetch(store.inboxList, around: key.selected)
        }
        .onChange(of: hub.selectedItems) { _, items in LastSelection.save(items) }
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
        .alert("Published", isPresented: publishedBinding, presenting: window.publishedURL) { url in
            Button("Open PR") { openURL(url) }
            Button("Done") {}
        } message: { url in
            Text(url.absoluteString)
        }
    }

    @ViewBuilder private var detail: some View {
        if let model = hub.selectedModel {
            ReviewDetail(model: model, window: window)
        } else if let item = shownInboxItem {
            InboxPane(item: item, window: window)
        } else if !hub.selectedInboxIDs.isEmpty {
            InboxDetail(items: store.inboxItems(hub.selectedInboxIDs))
        } else if let projectId = hub.selectedProject {
            ProjectPage(projectId: projectId).id(projectId)
        } else if hub.selectedItems.count > 1 {
            SelectionSummary(selection: hub.selectedItems)
        } else {
            ContentUnavailableView {
                Label { Text("Nothing to review") } icon: { GlyphImage(Octicon.gitPullRequest.symbol) }
            } description: {
                Text("Branches Claude registers for review and your GitHub drafts show up here.")
            }
        }
    }

    private var shownInboxItem: InboxItem? { window.shownInboxItem(hub: hub, store: store) }

    /// A PR shows as a review, so its inspector is the review's.
    private var shownReview: ReviewModel? { window.shownReview(hub: hub, store: store, preferred: inboxMode) }

    /// An issue open in native mode has a summary for the inspector.
    private var inspectedInboxItem: InboxItem? {
        guard let item = shownInboxItem, window.inboxMode(for: item.id, preferred: inboxMode) == .native,
              InboxSubject(item) != .summary
        else { return nil }
        return item
    }

    /// Opening marks the thread read through the API, which a GitHub page would also do, so native mode does too.
    private func show(_ opening: InboxOpening?) {
        guard let opening, let item = inbox.item(opening.id) else { return }
        window.openThread(item.id)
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
        if let model = shownReview {
            if window.pane(for: model) == .conversation {
                ConversationInspector(model: model)
                    .environment(\.openURL, OpenURLAction { url in
                        window.openLink(url, hub: hub)
                        return .handled
                    })
            } else {
                FileInspector(model: model, page: window.page)
            }
        } else if let item = inspectedInboxItem {
            InboxInspector(item: item, threads: window.inboxThreads)
        } else {
            ContentUnavailableView("No files", systemImage: "doc.on.doc")
        }
    }

    /// Only a review, or a PR or issue in the inbox, has a summary; a project page gets the full width.
    private var isInspectable: Bool { shownReview != nil || inspectedInboxItem != nil }

    private var inspectorBinding: Binding<Bool> {
        let inspectable = isInspectable
        return Binding(get: { window.showsInspector && inspectorHeld }, set: { shown in
            if inspectable { window.showsInspector = shown }
        })
    }

    /// Opens the inspector at once but closes it only once nothing inspectable stayed selected for a moment, unanimated:
    /// marking inbox threads done quickly flipped it within one collapse animation, which crashed AppKit's split view.
    private func holdInspector(_ inspectable: Bool) async {
        if inspectable {
            inspectorHeld = true
            return
        }
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { inspectorHeld = false }
    }

    private var mergePromptBinding: Binding<MergePrompt?> {
        Binding(get: { store.mergePrompt }, set: { store.mergePrompt = $0 })
    }

    private var publishedBinding: Binding<Bool> {
        Binding(get: { window.publishedURL != nil }, set: { if !$0 { window.publishedURL = nil } })
    }
}

/// What the inbox prefetch follows: the threads as they last moved, and the selection to fetch around.
private struct InboxPrefetchKey: Equatable {
    var threads: [String]
    var selected: InboxItem.ID?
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
            Text("Group them into a project, or right-click to move them into an existing one.")
        } actions: {
            Button("New Project from Selection") {
                let name = ProjectMembership.suggestedName(titles: items.map(\.title), sessionTitle: nil, firstPrompt: nil)
                if let id = projects.create(name: name, members: items.map(\.member)) { hub.selectedProject = id }
            }
            .disabled(items.isEmpty)
        }
    }
}
