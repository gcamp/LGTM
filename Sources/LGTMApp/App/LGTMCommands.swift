import SwiftUI

extension FocusedValues {
    @Entry var mainWindow: MainWindowState?
}

/// The main menu: opening the window, the View toggles and the Review menu, acting on the selected review.
struct LGTMCommands: Commands {
    let store: AppStore
    let hub: ReviewHub
    let poller: PRPoller
    let inbox: InboxPoller
    let projects: ProjectStore
    let quickActions: QuickActionRunner
    @FocusedValue(\.mainWindow) private var window
    @AppStorage(SidebarFilter.storageKey) private var filter = SidebarFilter()
    @AppStorage(Preferences.inboxViewModeKey) private var inboxMode = InboxViewMode.native
    @Environment(\.openWindow) private var openWindow

    /// The selected review, or the inbox PR open as one, when the main window is focused and nothing modal covers it.
    private var model: ReviewModel? {
        guard let window, !window.isPresenting, store.mergePrompt == nil,
              let model = window.shownReview(hub: hub, store: store, preferred: inboxMode), !model.isBusy
        else { return nil }
        return model
    }

    /// Publishing, discarding and snoozing belong to the user's own reviews, not to a PR opened from the inbox.
    private var ownsReview: Bool { model != nil && hub.selectedModel != nil }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open \(AppName.display) Window") {
                openWindow(id: MainWindow.id)
                NSApp.activate()
            }
            .keyboardShortcut("0")
        }
        CommandGroup(replacing: .textEditing) {
            let finder = window?.isPresenting == false ? window?.finder : nil
            Button("Find…") { finder?.show() }
                .keyboardShortcut("f")
                .disabled(finder?.canFind != true)
            Button("Find Next") { finder?.find() }
                .keyboardShortcut("g")
                .disabled(finder?.canFind != true || finder?.text.isEmpty != false)
            Button("Find Previous") { finder?.find(backwards: true) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(finder?.canFind != true || finder?.text.isEmpty != false)
        }
        CommandGroup(before: .sidebar) {
            paneCommands
            Divider()
        }
        SidebarCommands()
        CommandGroup(after: .sidebar) {
            Button(window?.showsInspector == false ? "Show Files" : "Hide Files") { window?.showsInspector.toggle() }
                .keyboardShortcut("0", modifiers: [.command, .option])
                .disabled(window == nil)
            Divider()
            Button("Refresh Pull Requests") {
                Task {
                    await poller.refresh()
                    await inbox.refresh()
                    await hub.refresh()
                }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            Divider()
            Toggle("Filter: Needs Me", isOn: needsMeBinding)
                .keyboardShortcut("f", modifiers: [.command, .option])
            Button("Search Sidebar") { hub.focusSidebarSearch() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(window == nil || window?.isPresenting == true)
            Button("Clear Filter") { filter = SidebarFilter() }
                .disabled(!filter.isActive)
            Divider()
            Toggle("Show Archived Projects", isOn: showsArchivedBinding)
            Button("Suggest Projects Again") { Task { await projects.resuggest() } }
                .help("Brings back dismissed suggestions and looks again for sessions that made several PRs")
        }
        CommandMenu("Review") {
            reviewActions
            Divider()
            Menu("Quick Actions") {
                if let target = model?.target {
                    QuickActionMenu(target: target).environment(store).environment(quickActions)
                }
            }
            .disabled(model == nil)
            Divider()
            navigation
        }
        CommandMenu("Inbox") {
            let items = selectedInbox
            Button("Open") { if let item = items.first { hub.openInbox(item.id) } }
                .disabled(items.count != 1)
            Button("Open in Browser") { openInBrowser(items) }
                .keyboardShortcut(items.isEmpty ? nil : Self.openInBrowserShortcut)
                .disabled(items.isEmpty)
            Toggle("Show GitHub Page", isOn: githubPageBinding)
                .keyboardShortcut("g", modifiers: [.command, .option])
                .disabled(window == nil || window?.isPresenting == true)
            Button("Mark as Read") { inbox.markRead(items) }
                .keyboardShortcut("u", modifiers: [.command, .shift])
                .disabled(!items.contains(where: \.unread))
            Button("Mark as Done") { inbox.markDone(items) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(items.isEmpty)
            Divider()
            Button("Mark All as Done…") { hub.confirmingAllInboxDone = true }
                .disabled(window == nil || window?.isPresenting == true || store.inboxList.isEmpty)
        }
    }

    /// Shared with the Review menu, which only takes it while no notification is selected.
    private static let openInBrowserShortcut = KeyboardShortcut("o", modifiers: [.command, .shift])

    /// The open thread goes where the user navigated to in the window.
    private func openInBrowser(_ items: [InboxItem]) {
        for item in items {
            inbox.openInBrowser(item, at: window?.browserURL(for: item))
        }
    }

    /// Checked while threads open as their GitHub page; the open thread counts its one-off page too.
    private var githubPageBinding: Binding<Bool> {
        Binding(get: {
            let opened = window?.openedThreadId.flatMap { window?.inboxMode(for: $0, preferred: inboxMode) }
            return (opened ?? inboxMode) == .web
        }, set: { on in
            window?.setInboxMode(on ? .web : .native)
        })
    }

    /// Notifications selected in the main window, when it is focused and nothing modal covers it.
    private var selectedInbox: [InboxItem] {
        guard let window, !window.isPresenting else { return [] }
        return store.inboxItems(hub.selectedInboxIDs)
    }

    @ViewBuilder private var reviewActions: some View {
        let hasContext = model?.context != nil
        Button(model?.destination == .github ? "Submit Review on GitHub…" : "Send Review to Claude…") { window?.sheet = .send }
            .keyboardShortcut(.return)
            .disabled(!hasContext)
        Button("Approve…") {
            model?.setDestination(.github)
            window?.sheet = .approve
        }
        .keyboardShortcut("a", modifiers: [.command, .shift])
        .disabled(!hasContext || !canApprove)
        Button("Publish…") { window?.confirmingPublish = true }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(!hasContext || model?.canPublish != true || !ownsReview)
        Button("Discard…") { window?.sheet = .discard }
            .keyboardShortcut(.delete)
            .disabled(!hasContext || !ownsReview)
        Divider()
        Button("Edit Title and Description") { window?.editHeader() }
            .keyboardShortcut("e", modifiers: [.command, .option])
            .disabled(model?.diff == nil)
        Button(isShowingConversation ? "Reload Conversation" : "Reload Diff") { if let model { window?.reload(model) } }
            .keyboardShortcut("r")
            .disabled(model == nil || model?.isLoading == true)
        Toggle("Show Changes Since Last Review", isOn: sinceLastReviewBinding)
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(model?.canToggleSinceLastReview != true || model?.isLoading == true)
        let handleable = window?.isPresenting == false ? model.flatMap { store.handleablePR($0.target) } : nil
        Button(handleable.map { HandledAction(prs: [$0]).title } ?? "Mark as Handled") {
            if let handleable { store.toggleHandled([handleable]) }
        }
        .keyboardShortcut("h", modifiers: [.command, .shift])
        .disabled(handleable == nil)
        let snoozable = window?.isPresenting == false && store.snoozePrompt == nil && ownsReview ? model?.target : nil
        Button("Snooze…") { if let snoozable { store.snoozePrompt = SnoozePrompt(targets: [snoozable]) } }
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(snoozable == nil)
        Button("Unsnooze") { if let snoozable { store.unsnooze([snoozable]) } }
            .keyboardShortcut("s", modifiers: [.command, .option, .shift])
            .disabled(snoozable.map { !store.isSnoozed($0) } ?? true)
        let mergeable = window?.isPresenting == false ? model.flatMap { store.mergeablePR($0.target) } : nil
        Button("Merge…") { if let mergeable { store.promptMerge(mergeable) } }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(mergeable == nil)
        Button("Open in Browser") { if let model { window?.openInBrowser(model) } }
            .keyboardShortcut(selectedInbox.isEmpty ? Self.openInBrowserShortcut : nil)
            .disabled(model?.context?.pullRequest == nil)
        CopyMenu(
            items: window?.isPresenting == false ? (model.flatMap { store.sidebarItem($0.target) }).map { [$0] } ?? [] : [],
            linkShortcut: KeyboardShortcut("c", modifiers: [.command, .shift]))
        Button("Show Project Notes") { if let id = hub.selectedReviewProject?.id { hub.selectedProject = id } }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(window == nil || window?.isPresenting == true || hub.selectedReviewProject == nil)
    }

    @ViewBuilder private var navigation: some View {
        let canNavigate = window != nil && window?.isPresenting == false
        Button("Next Review") { hub.selectReview(offset: 1) }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(!canNavigate)
        Button("Previous Review") { hub.selectReview(offset: -1) }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            .disabled(!canNavigate)
        Button("Next File") { window?.stepFile(1) }
            .keyboardShortcut("]")
            .disabled(model?.files.isEmpty != false || isShowingConversation)
        Button("Previous File") { window?.stepFile(-1) }
            .keyboardShortcut("[")
            .disabled(model?.files.isEmpty != false || isShowingConversation)
        Button("Next Comment") { window?.stepComment(1) }
            .keyboardShortcut("'")
            .disabled(model?.comments.isEmpty != false || isShowingConversation)
        Button("Previous Comment") { window?.stepComment(-1) }
            .keyboardShortcut("'", modifiers: [.command, .shift])
            .disabled(model?.comments.isEmpty != false || isShowingConversation)
    }

    /// Conversation ⌘1 and Changes ⌘2, like the tabs of a PR on GitHub.
    @ViewBuilder private var paneCommands: some View {
        ForEach(Array(ReviewPane.allCases.enumerated()), id: \.element) { index, pane in
            Toggle(pane.title, isOn: paneBinding(pane))
                .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                .disabled(model == nil || (pane == .conversation && model?.pullRequestRef == nil))
        }
    }

    /// GitHub refuses an approval from the PR's author, and trials have nowhere to approve.
    private var canApprove: Bool {
        guard let model, model.canSubmitToGitHub else { return false }
        return model.conversation.conversation?.can.review ?? true
    }

    private var isShowingConversation: Bool {
        guard let model, let window else { return false }
        return window.pane(for: model) == .conversation
    }

    private func paneBinding(_ pane: ReviewPane) -> Binding<Bool> {
        Binding(get: { model.flatMap { window?.pane(for: $0) } == pane }, set: { _ in
            if let model { window?.show(pane, for: model) }
        })
    }

    private var needsMeBinding: Binding<Bool> {
        Binding(get: { filter.isNeedsMe }, set: { filter = SidebarFilter(statuses: $0 ? SidebarStatus.needsMe : []) })
    }

    private var showsArchivedBinding: Binding<Bool> {
        Binding(get: { store.showsArchivedProjects }, set: { store.showsArchivedProjects = $0 })
    }

    private var sinceLastReviewBinding: Binding<Bool> {
        Binding(get: { model?.mode == .sinceLastReview }, set: { _ in
            if let model { window?.toggleSinceLastReview(model) }
        })
    }
}
