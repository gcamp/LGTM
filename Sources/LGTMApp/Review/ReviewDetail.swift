import SwiftUI

/// The selected review: its header and diff in the page, the toolbar, and the send/discard/publish flows. A PR opened
/// from the inbox shows here too, without the publish and discard that only the user's own reviews have.
struct ReviewDetail: View {
    @State private var hasGlassBanners = false
    @Environment(ClaudeHealthMonitor.self) private var health: ClaudeHealthMonitor?
    @Environment(AppStore.self) private var store
    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(ReviewHub.self) private var hub
    @Environment(ReviewActions.self) private var actions
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.openURL) private var openURL
    @AppStorage(Preferences.hidesWhitespaceKey) private var hidesWhitespace = Preferences.defaultHidesWhitespace
    @AppStorage(Preferences.agentAppKey) private var agentApp = AgentApp.claude
    let model: ReviewModel
    @Bindable var window: MainWindowState
    var inboxItem: InboxItem? = nil

    var body: some View {
        let pane = window.pane(for: model)
        let ref = model.pullRequestRef
        content(pane)
            .task(id: ref) {
                guard let ref else { return }
                await model.conversation.loadIfStale(
                    ref, updatedAt: remotePR?.updatedAt ?? inboxItem?.updatedAt, status: remotePR?.status)
            }
            .prefetchesMergeInfo(ref, conversation: model.conversation.conversation)
            .onChange(of: remotePR) { _, pr in
                guard let ref, model.conversation.isStale(comparedWith: pr) else { return }
                Task { await model.conversation.load(ref) }
            }
            .onChange(of: inboxItem?.updatedAt) { _, updatedAt in
                guard let ref, let updatedAt else { return }
                Task { await model.conversation.loadIfStale(ref, updatedAt: updatedAt) }
            }
            .task(id: ConversationVisit(ref: ref, pane: pane)) {
                if let ref, pane == .conversation { model.conversation.beginVisit(ref) }
            }
            .onChange(of: model.conversation.conversation?.updatedAt) {
                if let ref, window.pane(for: model) == .conversation { model.conversation.markSeen(ref) }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { statusBar }
            .navigationSubtitle(model.diff?.source ?? "")
            .toolbar { toolbar }
            .task(id: model.target) { await model.loadOrRefresh() }
            .waitTelemetry(
                .diff, subject: pane == .changes ? githubDiffSubject : nil, ready: model.diff != nil,
                failed: model.errorMessage != nil, loading: model.loadingFor, loadedBy: model.diffLoadedBy)
            .waitTelemetry(
                .conversation, subject: pane == .conversation ? ref?.waitSubject : nil,
                ready: model.conversation.conversation != nil, failed: model.conversation.errorMessage != nil,
                loading: model.conversation.loadingFor, loadedBy: model.conversation.loadedBy)
            .onChange(of: model.target, initial: true) { old, new in
                model.markRepliesRead()
                if old != new { store.tipWatcher.windowClosed(old) }
                store.tipWatcher.windowOpened(new)
            }
            .onDisappear { store.tipWatcher.windowClosed(model.target) }
            .onChange(of: store.tipWatcher.tips[model.target]) { _, tip in Task { await model.tipMoved(to: tip) } }
            .onChange(of: model.diff?.tip) { _, tip in hub.noteTip(tip, for: model.target) }
            .onChange(of: model.draft.delivery?.at) { Task { await hub.refresh() } }
            .onChange(of: controlActiveState) { _, state in
                if state == .key { Task { await model.reloadIfTipMoved() } }
            }
            .sheet(item: $window.sheet) { sheet in sheetContent(sheet) }
            .onChange(of: window.publishRequested) { _, requested in
                guard requested else { return }
                window.publishRequested = false
                if model.canPublish && !model.isBusy { publish() }
            }
            .alert(AppName.display, isPresented: errorBinding) {
                Button("OK") { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
    }

    /// The review's page under its banners, or a GitHub page opened from one of its links.
    @ViewBuilder private func content(_ pane: ReviewPane) -> some View {
        if window.isShowingWebPage(of: model) {
            ReviewWebPane(browser: window.reviewBrowser, close: window.closeWebPage)
                .findable(window.reviewBrowser.webView, finder: window.finder)
        } else {
            DiffWebView(
                page: window.page, document: model.document(for: pane, hidingWhitespace: hidesWhitespace), header: header,
                timeline: model.pullRequestRef == nil ? nil : model.conversation.document(key: model.target.storageKey), pane: pane)
                .overlay { placeholder(pane) }
                .findable(window.page.webView, finder: window.finder)
                .overlay(alignment: .top) { banners(pane) }
        }
    }

    /// Only pending work and review actions reserve space above the page.
    private func banners(_ pane: ReviewPane) -> some View {
        VStack(spacing: 0) {
            ReviewActionBar(model: model)
            GlassEffectContainer(spacing: 6) {
                VStack(spacing: 6) {
                    if model.isPublishing { PublishingBanner(label: publishingLabel) }
                    if let phase = model.deliveryPhase {
                        DeliveryBanner(
                            model: model, phase: phase, showThread: agentApp.hasThreadPanel ? { window.showThread(of: model.target) } : nil,
                            showLog: { window.sheet = .log })
                    } else if model.hasDeliveryReplies, let warning = health?.report?.warning {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .help("See Settings › Claude Code")
                            .compactBanner()
                    }
                    if let launch = quickActions.launches[model.target] {
                        QuickActionLaunchBanner(target: model.target, launch: launch)
                    } else if let run = quickActions.latestRun(for: model.target) {
                        QuickActionBanner(
                            run: run,
                            showThread: agentApp.hasThreadPanel ? { window.showThread(run.jobId, of: model.target) } : nil,
                            showLog: { window.sheet = .runLog })
                    }
                    if pane == .conversation { ConversationErrorBanner(model: model.conversation) }
                    if let pr = store.listedPR(model.target), pr.myTurn { MyTurnBanner(pr: pr) }
                }
            }
            .onGeometryChange(for: Bool.self) { $0.size.height > 0 } action: { hasGlassBanners = $0 }
            .padding(.horizontal, 10)
            .padding(.vertical, hasGlassBanners ? 8 : 0)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            window.page.pinnedInset = height
        }
    }

    private var header: DiffHeader? {
        ReviewHeader(model: model, store: store, hub: hub, inboxItem: inboxItem).header
    }

    /// A PR's diff comes from GitHub; a trial's is local, so it never waits on GitHub.
    private var githubDiffSubject: String? {
        guard case .pullRequest(let ref) = model.target else { return nil }
        return ref.waitSubject
    }

    /// The user's own open PR with nobody asked to review it; the loaded conversation is fresher than the list.
    private var needsReviewer: Bool {
        guard inboxItem == nil, model.pullRequestRef != nil else { return false }
        return model.conversation.conversation?.needsReviewer ?? remotePR?.needsReviewer ?? false
    }

    /// The listed PR behind this review, whose `updatedAt` and `status` tell when the conversation is stale.
    private var remotePR: RemotePR? {
        guard let ref = model.pullRequestRef else { return nil }
        return store.listedPR(.pullRequest(ref))
    }

    /// The Conversation view only needs the review's context or its conversation; the page shows the timeline's own loading state.
    @ViewBuilder private func placeholder(_ pane: ReviewPane) -> some View {
        if pane == .changes ? model.diff == nil : model.context == nil && model.conversation.conversation == nil {
            if model.isLoading {
                ProgressView(pane == .changes ? "Loading diff…" : "Loading…")
            } else if let errorMessage = model.errorMessage {
                ContentUnavailableView(
                    pane == .changes ? "Couldn't load the diff" : "Couldn't load the pull request",
                    systemImage: "exclamationmark.triangle", description: Text(errorMessage))
            }
        }
    }

    private var statusBar: some View {
        HStack {
            Text(model.statusMessage ?? "")
            Spacer()
            if model.isBusy || (model.isLoading && model.diff != nil) || model.conversation.isLoading {
                ProgressView().controlSize(.small)
            }
            if model.canToggleSinceLastReview && window.pane(for: model) == .changes {
                Toggle("Since last review", isOn: sinceLastReviewBinding)
                    .toggleStyle(.checkbox)
                    .help("Show only what changed since the review you last sent (⇧⌘L)")
            }
            if model.diff != nil && window.pane(for: model) == .changes {
                Toggle("Hide whitespace", isOn: $hidesWhitespace)
                    .toggleStyle(.checkbox)
                    .help("Leave out changes that only touch whitespace, like GitHub's Hide whitespace")
            }
            Text(model.pendingLabel)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.bar)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            if model.pullRequestRef != nil {
                Picker("View", selection: paneBinding) {
                    ForEach(ReviewPane.allCases) { pane in Text(pane.title).tag(pane) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .help("Show the PR's conversation (⌘1) or its changes (⌘2)")
            }
        }
        if needsReviewer {
            ToolbarItem(placement: .primaryAction) {
                Button("No Reviewer", systemImage: "exclamationmark.triangle.fill") {
                    window.show(.conversation, for: model)
                    window.showsInspector = true
                    model.reviewers.pickerRequested = true
                }
                .foregroundStyle(.status(.orange))
                .help("\(NoReviewerIcon.explanation). Click to pick one.")
            }
        }
        if model.canSubmitToGitHub {
            ToolbarItem(placement: .primaryAction) {
                DestinationPicker(model: model)
                    .padding(.vertical, 3)
                    .padding(.trailing, 3)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .padding(.trailing, 8)
            }
            .sharedBackgroundVisibility(.hidden)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button(model.destination.sendTitle, systemImage: model.destination == .claude ? "paperplane" : "checkmark.bubble") {
                window.sheet = .send
            }
            .help(model.destination == .claude
                ? "Send your comments to the Claude session (⌘↩)" : "Submit your comments as a review on GitHub (⌘↩)")
            if inboxItem == nil {
                if model.isPublishing {
                    ProgressView().controlSize(.small).help(publishingLabel)
                } else {
                    Button("Publish", systemImage: "checkmark.seal") { publish() }
                        .help("\(publishExplanation) (⇧⌘P)")
                        .disabled(!model.canPublish || model.isBusy)
                }
                Button("Discard", systemImage: "trash") { window.sheet = .discard }
                    .help("Discard this review (⌘⌫)")
                    .disabled(model.isBusy)
            }
            Menu("More", systemImage: "ellipsis.circle") {
                Button("Edit Title and Description", action: window.editHeader)
                Button(window.pane(for: model) == .conversation ? "Reload Conversation" : "Reload Diff") { window.reload(model) }
                Toggle("Show Changes Since Last Review", isOn: sinceLastReviewBinding)
                    .disabled(!model.canToggleSinceLastReview)
                Toggle("Hide Whitespace Changes", isOn: $hidesWhitespace)
                if model.context?.pullRequest != nil {
                    Button("Open in Browser") { window.openInBrowser(model) }
                }
                Divider()
                if model.canShowInAgentApp || model.deliverySessionId != nil {
                    if model.canShowInAgentApp {
                        Button(model.deliveryApp.openTitle) { Task { await model.showInAgentApp() } }
                    }
                    if model.deliverySessionId != nil {
                        Button("Show Log") { window.sheet = .log }
                    }
                    Divider()
                }
                Menu("Quick Actions", systemImage: "bolt") { QuickActionMenu(target: model.target) }
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if agentApp.hasThreadPanel {
                Button(action: window.toggleThread) {
                    Label {
                        Text(window.showsThread ? "Hide Thread" : "Show Thread")
                    } icon: {
                        Text("T3").font(.system(size: 15, weight: .semibold, design: .rounded)).fixedSize()
                    }
                }
                .help("Show or hide the T3 thread working on this review (⌃⌘T)")
            }
            let noun = window.pane(for: model) == .conversation ? "Summary" : "Files"
            Button(window.showsInspector ? "Hide \(noun)" : "Show \(noun)", systemImage: "sidebar.trailing") {
                window.showsInspector.toggle()
            }
            .help("Show or hide the inspector (⌥⌘0)")
        }
    }

    @ViewBuilder private func sheetContent(_ sheet: ReviewSheet) -> some View {
        switch sheet {
        case .send:
            SendReviewSheet(model: model)
        case .approve:
            SendReviewSheet(model: model, initialVerdict: .approve)
        case .discard:
            if let context = model.context { DiscardSheet(context: context, onDiscard: discard) }
        case .log:
            if let sessionId = model.deliverySessionId { SessionLogSheet(sessionId: sessionId) }
        case .runLog:
            if let sessionId = quickActions.latestRun(for: model.target)?.sessionId { SessionLogSheet(sessionId: sessionId) }
        }
    }

    private var paneBinding: Binding<ReviewPane> {
        Binding(get: { window.pane(for: model) }, set: { window.show($0, for: model) })
    }

    private var sinceLastReviewBinding: Binding<Bool> {
        Binding(get: { model.mode == .sinceLastReview }, set: { on in Task { await model.setMode(on ? .sinceLastReview : .full) } })
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { model.errorMessage != nil && model.diff != nil }, set: { if !$0 { model.errorMessage = nil } })
    }

    private var publishingLabel: String {
        if model.isCleaningUp { return "Claude is removing internal references…" }
        return model.context?.trial != nil ? "Pushing and opening the PR…" : "Marking the PR ready for review…"
    }

    private var publishExplanation: String {
        guard let context = model.context else { return "" }
        let cleanup = "Claude removes internal references, then LGTM"
        if let trial = context.trial {
            let stack = store.stacks.chain(of: model.target).contains { $0.pullRequest != nil } ? " It joins its stack on GitHub." : ""
            return (trial.draftPRNumber.map { "\(cleanup) pushes \(context.branch) and marks draft #\($0) ready." }
                ?? "\(cleanup) pushes \(context.branch) to origin and opens a PR against \(context.baseBranch).") + stack
        }
        return "\(cleanup) runs gh pr ready on #\(context.pullRequest?.number ?? 0)."
    }

    /// Opens the published PR in place of the trial or draft, listed at once though search lags.
    private func publish() {
        guard !actions.isPublishing(anyOf: [model.target]) else { return }
        window.publish([model.target], with: actions)
    }

    private func discard(_ options: Publishing.DiscardOptions) {
        let target = model.target
        Task {
            if await model.discard(options) { hub.finished(target) }
        }
    }
}

/// Shown while a publish cleans up, pushes and opens or readies the PR, which takes seconds.
private struct PublishingBanner: View {
    let label: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).frame(width: 22)
            Text(label)
            Spacer()
        }
        .bannerStrip(.accentColor)
    }
}
