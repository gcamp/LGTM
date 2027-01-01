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
    let actions: ReviewActions
    @FocusedValue(\.mainWindow) private var focusedWindow
    @AppStorage(SidebarFilter.storageKey) private var filter = SidebarFilter()
    @AppStorage(Preferences.hidesWhitespaceKey) private var hidesWhitespace = Preferences.defaultHidesWhitespace
    @AppStorage(Preferences.agentAppKey) private var agentApp = AgentApp.claude
    @Environment(\.openWindow) private var openWindow

    /// The main window's state while it has the keyboard; a debug run stands one in, as it never comes to the front.
    private var window: MainWindowState? { focusedWindow ?? DebugUI.focusedWindow }

    /// The selected review, or the inbox PR open as one, when the main window is focused and nothing modal covers it.
    private var model: ReviewModel? {
        guard let window, !window.isPresenting, store.mergePrompt == nil,
              let model = window.shownReview(hub: hub, store: store), !model.isBusy
        else { return nil }
        return model
    }

    /// Publishing, discarding and snoozing belong to the user's own reviews, not to a PR opened from the inbox.
    private var ownsReview: Bool { model != nil && hub.selectedModel != nil }

    /// The review on screen, or the selected project unless it's archived.
    private var snoozeSubject: SnoozeSubject? {
        if let id = hub.navigation.selectedProject { return projects.project(id)?.archived == false ? .project(id) : nil }
        return ownsReview ? model.map { .review($0.target) } : nil
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            let project = window?.isPresenting == false ? hub.navigation.selectedProject ?? hub.navigation.selectedReviewProject?.id : nil
            Button("New Thread in Project…") { if let project { openWindow.newThread(in: project) } }
                .keyboardShortcut("n")
                .disabled(project == nil)
            Divider()
            Button("Open \(AppName.display) Window") {
                openWindow(id: MainWindow.id)
                NSApp.activate()
            }
            .keyboardShortcut("0")
            Button("Show History") {
                openWindow(id: HistoryWindow.id)
                NSApp.activate()
            }
            .keyboardShortcut("y")
            Button("Show Cleanup") {
                openWindow(id: CleanupWindow.id)
                NSApp.activate()
            }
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
            if agentApp.hasThreadPanel {
                Button(window?.showsThread == true ? "Hide Thread" : "Show Thread") { window?.toggleThread() }
                    .keyboardShortcut("t", modifiers: [.command, .control])
                    .disabled(window == nil || model == nil)
            }
            Divider()
            Button("Refresh Pull Requests") {
                Task { await Refresh.all(poller: poller, inbox: inbox, hub: hub) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            Divider()
            Toggle("Filter: Needs Me", isOn: needsMeBinding)
                .keyboardShortcut("f", modifiers: [.command, .option])
            Toggle("Filter: Needs Me Now", isOn: needsMeNowBinding)
            Toggle("Filter: Unread", isOn: unreadBinding)
                .keyboardShortcut("u", modifiers: [.command, .option])
            Button("Search Sidebar") { hub.navigation.focusSidebarSearch() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(window == nil || window?.isPresenting == true)
            Button("Clear Filter") { filter = SidebarFilter() }
                .disabled(!filter.isActive)
            Divider()
            Picker("Sort By", selection: sortBinding) {
                ForEach(SidebarSort.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("Show Archived Projects", isOn: showsArchivedBinding)
            Button("Suggest Projects Again") { Task { await projects.resuggest() } }
                .help("Brings back dismissed suggestions and looks again for sessions that made several PRs")
        }
        CommandMenu("Review") {
            reviewActions
            Divider()
            let suggested = model.flatMap { model -> QuickAction? in
                guard window?.isShowingWebPage(of: model) == false else { return nil }
                return actions.abilities(for: model).suggestions.first
            }
            Button(suggested?.suggestionTitle ?? "Run Suggested Quick Action") {
                guard let suggested, let target = model?.target else { return }
                quickActions.trigger(suggested, on: target, store: store, editsPrompt: false, openWindow: openWindow)
            }
            .keyboardShortcut(ReviewActionBar.shortcut)
            .disabled(suggested == nil)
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
            InboxActions(items: selectedInbox, open: hub.navigation.openInbox, placement: .mainMenu).environment(inbox)
            Button(doneThreads.count > 1 ? "Mark \(doneThreads.count) as Done" : "Mark as Done") { inbox.markDone(doneThreads) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(doneThreads.isEmpty)
            Divider()
            Button(InboxPoller.confirmsMarkingAllDone(store.inboxList) ? "Mark All as Done…" : "Mark All as Done") {
                hub.markAllInboxDone(inbox)
            }
            .disabled(window == nil || window?.isPresenting == true || store.inboxList.isEmpty)
        }
    }

    /// The menu takes ⌘⌫ before a focused text field does: typed there, it deletes to the line's start as usual instead.
    private func deletedTextInFocusedField() -> Bool {
        guard NSApp.currentEvent?.type == .keyDown,
              let text = NSApp.keyWindow?.firstResponder as? NSTextView, text.isEditable
        else { return false }
        text.deleteToBeginningOfLine(nil)
        return true
    }

    /// Notifications selected in the main window, when it is focused and nothing modal covers it.
    private var selectedInbox: [InboxItem] {
        guard let window, !window.isPresenting else { return [] }
        return store.inboxItems(hub.navigation.selectedInboxIDs)
    }

    @ViewBuilder private var reviewActions: some View {
        let can = model.map { actions.abilities(for: $0) }
        let hasContext = model?.context != nil
        Button(model?.destination == .github ? "Submit Review on GitHub…" : "Send Review to Claude…") { window?.sheet = .send }
            .keyboardShortcut(.return)
            .disabled(!hasContext)
        Button("Approve…") {
            model?.setDestination(.github)
            window?.sheet = .approve
        }
        .keyboardShortcut("a", modifiers: [.command, .shift])
        .disabled(!hasContext || can?.approve == .no)
        let batch = window?.isPresenting == false && store.mergePrompt == nil ? actions.publishableSelection : []
        Button(batch.isEmpty ? "Publish" : "Publish \(batch.count) Items") {
            if batch.isEmpty { window?.publishRequested = true } else { window?.publish(batch, with: actions) }
        }
        .keyboardShortcut("p", modifiers: [.command, .shift])
        .disabled(batch.isEmpty && (!hasContext || can?.publish != true || model?.isBusy == true || !ownsReview))
        Button("Discard…") {
            if !deletedTextInFocusedField() { window?.sheet = .discard }
        }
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
        Toggle("Hide Whitespace Changes", isOn: $hidesWhitespace)
        let handleable = window?.isPresenting == false ? model.flatMap { store.handleablePR($0.target) } : nil
        Button(handleable.map { HandledAction(prs: [$0]).title } ?? "Mark as Handled") {
            if let handleable { store.toggleHandled([handleable]) }
        }
        .keyboardShortcut("h", modifiers: [.command, .shift])
        .disabled(handleable == nil)
        let markable = window?.isPresenting == false ? model.flatMap { store.markablePR($0.target) } : nil
        Button(markable.map { MyTurnAction(prs: [$0]).title } ?? "Mark as My Turn") {
            if let markable { store.toggleMyTurn([markable]) }
        }
        .keyboardShortcut("y", modifiers: [.command, .shift])
        .disabled(markable == nil)
        let snoozable = window?.isPresenting == false && store.snoozePrompt == nil ? snoozeSubject : nil
        Button("Snooze…") { if let snoozable { store.snoozePrompt = SnoozePrompt(subjects: [snoozable]) } }
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(snoozable == nil)
        Button("Unsnooze") { if let snoozable { store.unsnooze([snoozable]) } }
            .keyboardShortcut("s", modifiers: [.command, .option, .shift])
            .disabled(snoozable.flatMap { store.snooze(for: $0) } == nil)
        let trial = window?.isPresenting == false ? model.flatMap { store.trial($0.target) } : nil
        PriorityMenu(trials: trial.map { [$0] } ?? []).environment(projects)
        let mergePrompt = window?.isPresenting == false ? can?.mergePrompt : nil
        Button("Merge…") { if let mergePrompt { store.mergePrompt = mergePrompt } }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(mergePrompt == nil)
        // The Inbox menu's too: a shortcut that moves between two items beeps, as the menu bar updates after the key.
        Button("Open in Browser") {
            let threads = selectedInbox
            if threads.isEmpty, let model { window?.openInBrowser(model) } else { threads.forEach { inbox.openInBrowser($0) } }
        }
        .keyboardShortcut("o", modifiers: [.command, .shift])
        .disabled(selectedInbox.isEmpty && model?.context?.pullRequest == nil)
        Button(model?.deliveryApp.openTitle ?? AgentApp.preferred.openTitle) {
            if let model { Task { await model.showInAgentApp() } }
        }
        .keyboardShortcut(DeliveryBanner.openShortcut)
        .disabled(model?.canShowInAgentApp != true)
        CopyMenu(targets: copyTargets, linkShortcut: KeyboardShortcut("c", modifiers: [.command, .shift]))
        Button("Show Project Notes") { if let id = hub.navigation.selectedReviewProject?.id { hub.navigation.selectedProject = id } }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(window == nil || window?.isPresenting == true || hub.navigation.selectedReviewProject == nil)
    }

    /// The review's row, else the open PR's own facts, else the selected notifications.
    private var copyTargets: [CopyTarget] {
        guard let window, !window.isPresenting else { return [] }
        if let model, let item = store.sidebarItem(model.target) { return [item.copyTarget] }
        guard let model, let ref = model.pullRequestRef else { return selectedInbox.map(\.copyTarget) }
        return [CopyTarget(
            link: URL(string: "https://github.com/\(ref.repo)/pull/\(ref.number)"),
            branch: model.context?.branch ?? model.conversation.conversation?.headRef, reference: ref.description)]
    }

    /// What ⇧⌘D marks done: the selected notifications, or those folded into the selected review's row.
    private var doneThreads: [InboxItem] {
        guard let window, !window.isPresenting else { return [] }
        return hub.navigation.selection.map(store.rowNotifications) ?? selectedInbox
    }

    @ViewBuilder private var navigation: some View {
        let canNavigate = window != nil && window?.isPresenting == false
        Button("Next Review") { hub.navigation.selectReview(offset: 1) }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(!canNavigate)
        Button("Previous Review") { hub.navigation.selectReview(offset: -1) }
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

    private var isShowingConversation: Bool {
        guard let model, let window else { return false }
        return window.pane(for: model) == .conversation
    }

    private func paneBinding(_ pane: ReviewPane) -> Binding<Bool> {
        Binding(get: { model.flatMap { window?.pane(for: $0) } == pane }, set: { _ in
            if let model { window?.show(pane, for: model) }
        })
    }

    private var needsMeNowBinding: Binding<Bool> {
        Binding(get: { filter.isNeedsMeNow }, set: { filter.statuses = $0 ? SidebarStatus.needsMeNow : [] })
    }

    private var needsMeBinding: Binding<Bool> {
        Binding(get: { filter.isNeedsMe }, set: { filter.statuses = $0 ? SidebarStatus.needsMe : [] })
    }

    private var unreadBinding: Binding<Bool> {
        Binding(get: { filter.isUnread }, set: { filter.statuses = $0 ? [.unread] : [] })
    }

    private var sortBinding: Binding<SidebarSort> {
        Binding(get: { store.sidebarSort }, set: { store.sidebarSort = $0 })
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
