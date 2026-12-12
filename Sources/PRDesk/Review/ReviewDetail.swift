import SwiftUI

enum ReviewSheet: String, Identifiable {
    case send, discard, log, runLog
    var id: String { rawValue }
}

/// Per-window UI state the menu commands drive: sheets, the inspector and the shared diff page.
@MainActor
@Observable
final class MainWindowState {
    let page = DiffPage()
    let inboxBrowser = InboxBrowser()
    var showsInspector = true
    var sheet: ReviewSheet?
    var confirmingPublish = false
    var publishedURL: URL?

    /// While a sheet or dialog is up, menu shortcuts must not reach the review behind it.
    var isPresenting: Bool { sheet != nil || confirmingPublish || publishedURL != nil }

    func reload(_ model: ReviewModel) {
        Task { await model.load() }
    }

    func toggleSinceLastReview(_ model: ReviewModel) {
        Task { await model.setMode(model.mode == .full ? .sinceLastReview : .full) }
    }

    func editHeader() {
        page.call("editHeader")
    }

    func stepFile(_ delta: Int) {
        page.call("stepFile", delta)
    }

    func openInBrowser(_ model: ReviewModel) {
        if let url = model.context?.pullRequest?.url { NSWorkspace.shared.open(url) }
    }
}

/// The selected review: its header and diff in the page, the toolbar, and the send/discard/publish flows.
struct ReviewDetail: View {
    @Environment(AppStore.self) private var store
    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(ReviewHub.self) private var hub
    @Environment(PRPoller.self) private var poller
    @Environment(\.controlActiveState) private var controlActiveState
    let model: ReviewModel
    @Bindable var window: MainWindowState

    var body: some View {
        DiffWebView(page: window.page, document: model.document, header: header)
            .overlay { placeholder }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    if let phase = model.deliveryPhase {
                        DeliveryBanner(model: model, phase: phase) { window.sheet = .log }
                    }
                    if let run = quickActions.latestRun(for: model.target) {
                        QuickActionBanner(run: run) { window.sheet = .runLog }
                    }
                    if let pr = store.handleablePR(model.target) { HandledBanner(pr: pr) }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { statusBar }
            .navigationSubtitle(model.diff?.source ?? "")
            .toolbar { toolbar }
            .task(id: model.target) { await model.loadOrRefresh() }
            .onChange(of: model.target, initial: true) { old, new in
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
            .confirmationDialog(publishQuestion, isPresented: $window.confirmingPublish) {
                Button("Publish") { Task { await publish() } }
            } message: {
                Text(publishExplanation)
            }
            .alert(AppName.display, isPresented: errorBinding) {
                Button("OK") { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
    }

    private var header: DiffHeader? {
        guard let context = model.context else { return nil }
        return DiffHeader(
            key: model.target.storageKey, title: context.title, body: context.body, meta: metadata(context),
            editNote: context.trial == nil ? "Kept in \(AppName.display) and applied to the PR when you publish." : nil)
    }

    private func metadata(_ context: ReviewContext) -> [DiffHeader.Item] {
        var items: [DiffHeader.Item] = []
        if let pullRequest = context.pullRequest {
            items.append(.init(text: "\(pullRequest.repo)#\(pullRequest.number)", url: pullRequest.url.absoluteString))
        } else if let repoPath = context.repoPath {
            items.append(.init(text: URL(fileURLWithPath: repoPath).lastPathComponent))
        }
        items.append(.init(text: "\(context.branch) → \(context.baseBranch)"))
        if let project = store.project(for: model.target) {
            items.append(.init(text: "Project: \(project.name)", linkTitle: "Notes", linkAction: "open-project"))
        }
        items.append(sessionItem(context))
        if let age = age(of: context) { items.append(.init(text: age)) }
        items.append(store.snoozeHeaderItem(for: model.target))
        return items
    }

    /// The session the last send reached counts as the review's session, e.g. one PRDesk started.
    private func sessionItem(_ context: ReviewContext) -> DiffHeader.Item {
        var context = context
        if let sessionId = model.deliverySessionId { context.sessionId = sessionId }
        if let session = hub.liveSession(for: context) {
            let activity = session.status.map { " (\($0))" } ?? ""
            return .init(text: "Claude session \(session.displayName)\(activity)", tone: "live")
        }
        return .init(text: context.sessionId == nil ? "No Claude session" : "Claude session not running")
    }

    private func age(of context: ReviewContext) -> String? {
        if let trial = context.trial { return "created \(trial.createdAt.formatted(.relative(presentation: .named)))" }
        guard let pullRequest = context.pullRequest,
              let remote = store.remotePRs.first(where: { $0.repo == pullRequest.repo && $0.number == pullRequest.number })
        else { return nil }
        return "updated \(remote.updatedAt.formatted(.relative(presentation: .named)))"
    }

    @ViewBuilder private var placeholder: some View {
        if model.diff == nil {
            if model.isLoading {
                ProgressView("Loading diff…")
            } else if let errorMessage = model.errorMessage {
                ContentUnavailableView("Couldn't load the diff", systemImage: "exclamationmark.triangle", description: Text(errorMessage))
            }
        }
    }

    private var statusBar: some View {
        HStack {
            Text(model.statusMessage ?? "")
            Spacer()
            if model.isBusy || (model.isLoading && model.diff != nil) { ProgressView().controlSize(.small) }
            if model.canToggleSinceLastReview {
                Toggle("Since last review", isOn: sinceLastReviewBinding)
                    .toggleStyle(.checkbox)
                    .help("Show only what changed since the review you last sent (⇧⌘L)")
            }
            Text(model.pendingCount == 1 ? "1 pending" : "\(model.pendingCount) pending")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.bar)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button("Send Review to Claude", systemImage: "paperplane") { window.sheet = .send }
                .help("Send your comments to the Claude session (⌘↩)")
            Button("Publish", systemImage: "checkmark.seal") { window.confirmingPublish = true }
                .help(publishExplanation)
                .disabled(!model.canPublish)
            Button("Discard", systemImage: "trash") { window.sheet = .discard }
                .help("Discard this review (⌘⌫)")
            Menu("More", systemImage: "ellipsis.circle") {
                Button("Edit Title and Description", action: window.editHeader)
                Button("Reload Diff") { window.reload(model) }
                Toggle("Show Changes Since Last Review", isOn: sinceLastReviewBinding)
                    .disabled(!model.canToggleSinceLastReview)
                if model.context?.pullRequest != nil {
                    Button("Open in Browser") { window.openInBrowser(model) }
                }
                Divider()
                Menu("Quick Actions", systemImage: "bolt") { QuickActionMenu(target: model.target) }
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button(window.showsInspector ? "Hide Files" : "Show Files", systemImage: "sidebar.trailing") {
                window.showsInspector.toggle()
            }
            .help("Show or hide the file list (⌥⌘0)")
        }
    }

    @ViewBuilder private func sheetContent(_ sheet: ReviewSheet) -> some View {
        switch sheet {
        case .send:
            SendReviewSheet(model: model)
        case .discard:
            if let context = model.context { DiscardSheet(context: context, onDiscard: discard) }
        case .log:
            if let sessionId = model.deliverySessionId { SessionLogSheet(sessionId: sessionId) }
        case .runLog:
            if let sessionId = quickActions.latestRun(for: model.target)?.sessionId { SessionLogSheet(sessionId: sessionId) }
        }
    }

    private var sinceLastReviewBinding: Binding<Bool> {
        Binding(get: { model.mode == .sinceLastReview }, set: { on in Task { await model.setMode(on ? .sinceLastReview : .full) } })
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { model.errorMessage != nil && model.diff != nil }, set: { if !$0 { model.errorMessage = nil } })
    }

    private var publishQuestion: String {
        model.context?.trial != nil ? "Push and open a ready PR?" : "Mark this draft ready for review?"
    }

    private var publishExplanation: String {
        guard let context = model.context else { return "" }
        if let trial = context.trial {
            return trial.draftPRNumber.map { "Pushes \(context.branch) and marks draft #\($0) ready." }
                ?? "Pushes \(context.branch) to origin and opens a PR against \(context.baseBranch)."
        }
        return "Runs gh pr ready on #\(context.pullRequest?.number ?? 0)."
    }

    private func publish() async {
        let target = model.target
        guard let url = await model.publish() else { return }
        hub.finished(target)
        window.publishedURL = url
        await poller.refresh()
    }

    private func discard(_ options: Publishing.DiscardOptions) {
        let target = model.target
        Task {
            if await model.discard(options) { hub.finished(target) }
        }
    }
}

private struct SendReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let model: ReviewModel
    @State private var overall = ""
    @State private var showingPreview = false
    @State private var liveSession: LiveSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Send review to Claude").font(.headline)
            Text(summary).foregroundStyle(.secondary)
            TextEditor(text: $overall)
                .frame(minHeight: 140)
                .border(.separator)
                .onChange(of: overall) { model.updateOverallComment(overall) }
            DisclosureGroup("Message preview", isExpanded: $showingPreview) {
                ScrollView {
                    Text(model.formattedReview() ?? "")
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 220)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Send") {
                    dismiss()
                    Task { await model.sendReview() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.isSending)
            }
        }
        .padding(20)
        .frame(width: 640)
        .onAppear {
            overall = model.draft.overallComment
            liveSession = model.context.flatMap { try? LiveSessionRegistry.deliverableSession(for: $0) }
        }
    }

    private var summary: String {
        let comments = model.draft.pendingComments.count
        let replies = model.draft.pendingFollowUps.count
        var parts = [comments == 1 ? "1 new comment" : "\(comments) new comments"]
        if replies > 0 { parts.append(replies == 1 ? "1 reply" : "\(replies) replies") }
        return "\(parts.joined(separator: ", ")) · \(destination). Overall comment:"
    }

    private var destination: String {
        if let liveSession { return "goes to live session \(liveSession.displayName)" }
        if let sessionId = model.deliverySessionId ?? model.context?.sessionId {
            return "resumes session \(sessionId.prefix(8)) in the background"
        }
        return "starts a new background Claude session"
    }
}

private struct DiscardSheet: View {
    @Environment(\.dismiss) private var dismiss
    let context: ReviewContext
    let onDiscard: (Publishing.DiscardOptions) -> Void
    @State private var options = Publishing.DiscardOptions()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Discard “\(context.title)”?").font(.headline)
            if let trial = context.trial {
                Text("Removes the \(AppName.display) record and your unsent comments.").foregroundStyle(.secondary)
                if Publishing.hasSeparateWorktree(trial) {
                    Toggle("Remove the worktree at \(trial.worktreePath)", isOn: $options.removeWorktree)
                }
                Toggle("Delete the branch \(trial.branch)", isOn: $options.deleteBranch)
                    .disabled(Publishing.hasSeparateWorktree(trial) && !options.removeWorktree)
            } else if let pullRequest = context.pullRequest {
                Text("Forgets your unsent comments for #\(pullRequest.number).").foregroundStyle(.secondary)
                Toggle("Close PR #\(pullRequest.number) on GitHub", isOn: $options.closePullRequest)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Discard", role: .destructive) { dismiss(); onDiscard(options) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

/// Above a changes-requested PR: marks the requested changes as dealt with, which takes it out of the badge.
private struct HandledBanner: View {
    @Environment(AppStore.self) private var store
    let pr: RemotePR

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: pr.handled ? "checkmark.circle.fill" : Glyph(section: pr.section).symbol)
                .foregroundStyle(pr.handled ? Color.secondary : Glyph(section: pr.section).color)
                .font(.title3)
                .frame(width: 22)
            Text(pr.handled ? "Changes requested, handled" : "Changes requested")
                .font(.callout.weight(.semibold))
            Spacer(minLength: 8)
            if pr.handled {
                Button("Unmark as Handled") { store.setHandled(false, for: pr) }
                    .help("Unmark as Handled (⇧⌘H)")
            } else {
                Button("Mark as Handled", systemImage: "checkmark.circle") { store.setHandled(true, for: pr) }
                    .buttonStyle(.borderedProminent)
                    .help("Mark as Handled (⇧⌘H)")
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background((pr.handled ? Color.secondary : Glyph(section: pr.section).color).opacity(0.12))
        .overlay(alignment: .bottom) { Divider() }
        .background(.bar)
    }
}
