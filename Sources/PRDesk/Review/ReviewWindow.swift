import SwiftUI

struct ReviewWindow: View {
    @Environment(AppStore.self) private var store
    let target: ReviewTarget?

    var body: some View {
        if let target {
            ReviewScreen(target: target, tipWatcher: store.tipWatcher).id(target)
        } else {
            ContentUnavailableView("Nothing to review", systemImage: "arrow.triangle.pull")
        }
    }
}

private enum ReviewSheet: String, Identifiable {
    case editTitle, send, discard
    var id: String { rawValue }
}

private struct ReviewScreen: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var model: ReviewModel
    @State private var sheet: ReviewSheet?
    @State private var confirmingPublish = false
    @State private var publishedURL: URL?
    @State private var showingPublished = false

    @Environment(\.controlActiveState) private var controlActiveState

    init(target: ReviewTarget, tipWatcher: BranchTipWatcher) {
        _model = State(initialValue: ReviewModel(target: target, tipWatcher: tipWatcher))
    }

    var body: some View {
        DiffWebView(document: document, onEvent: handle)
            .overlay { placeholder }
            .safeAreaInset(edge: .bottom, spacing: 0) { statusBar }
            .navigationTitle(model.context?.title ?? "Review")
            .navigationSubtitle(subtitle)
            .toolbar { toolbar }
            .frame(minWidth: 900, minHeight: 600)
            .task { await model.load() }
            .onChange(of: store.localTrials) { model.refreshTrial(from: store.localTrials) }
            .onAppear { store.tipWatcher.windowOpened(model.target) }
            .onDisappear { store.tipWatcher.windowClosed(model.target) }
            .onChange(of: store.tipWatcher.tips[model.target]) { _, tip in Task { await model.tipMoved(to: tip) } }
            .onChange(of: controlActiveState) { _, state in
                if state == .key { Task { await model.reloadIfTipMoved() } }
            }
            .sheet(item: $sheet) { sheet in sheetContent(sheet) }
            .confirmationDialog(publishQuestion, isPresented: $confirmingPublish) {
                Button("Publish") { Task { await publish() } }
            } message: {
                Text(publishExplanation)
            }
            .alert("Published", isPresented: $showingPublished) {
                if let publishedURL { Button("Open PR") { openURL(publishedURL); dismiss() } }
                Button("Done") { dismiss() }
            } message: {
                Text(publishedURL?.absoluteString ?? "")
            }
            .alert("PRDesk", isPresented: errorBinding) {
                Button("OK") { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
    }

    private var document: DiffDocument? {
        model.diff.map { DiffDocument(version: model.diffVersion, patch: $0.patch, comments: model.comments) }
    }

    private var subtitle: String {
        guard let context = model.context else { return "" }
        var parts = [context.branch]
        if let diff = model.diff { parts.append(diff.source) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var placeholder: some View {
        if model.diff == nil {
            if model.isLoading {
                ProgressView("Loading diff…")
            } else if let errorMessage = model.errorMessage {
                ContentUnavailableView("Couldn't load the diff", systemImage: "exclamationmark.triangle", description: Text(errorMessage))
            }
        } else if model.diff?.patch.isEmpty == true {
            ContentUnavailableView("No changes", systemImage: "checkmark", description: Text("The branch matches its base."))
        }
    }

    private var statusBar: some View {
        HStack {
            Text(model.statusMessage ?? "")
            if model.offersClaudeApp && !model.isBusy {
                Button("Open in Claude app") { Task { await model.openInClaudeApp() } }
                    .buttonStyle(.link)
                    .help("Resumes the session in the Claude desktop app and sends this review to it")
            }
            Spacer()
            if model.isBusy || (model.isLoading && model.diff != nil) { ProgressView().controlSize(.small) }
            Text(model.comments.count == 1 ? "1 comment" : "\(model.comments.count) comments")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.bar)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button("Edit Title", systemImage: "pencil") { sheet = .editTitle }
                .help("Edit the PR title and description")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if model.diff?.canShowSinceLastReview == true || model.mode == .sinceLastReview {
                Picker("Diff", selection: modeBinding) {
                    Text("Full diff").tag(DiffMode.full)
                    Text("Since last review").tag(DiffMode.sinceLastReview)
                }
                .pickerStyle(.segmented)
            }
            Button("Reload", systemImage: "arrow.clockwise") { Task { await model.load() } }
            if let url = model.context?.pullRequest?.url {
                Button("Open in Browser", systemImage: "safari") { openURL(url) }
            }
            Button("Send Review to Claude", systemImage: "paperplane") { sheet = .send }
            Button("Discard", systemImage: "trash") { sheet = .discard }
            Button("Publish", systemImage: "checkmark.seal") { confirmingPublish = true }
                .help(publishExplanation)
        }
    }

    @ViewBuilder private func sheetContent(_ sheet: ReviewSheet) -> some View {
        switch sheet {
        case .editTitle:
            TitleBodySheet(title: model.context?.title ?? "", bodyText: model.context?.body ?? "", onSave: model.saveTitleAndBody)
        case .send:
            SendReviewSheet(model: model)
        case .discard:
            if let context = model.context { DiscardSheet(context: context, onDiscard: discard) }
        }
    }

    private var modeBinding: Binding<DiffMode> {
        Binding(get: { model.mode }, set: { mode in Task { await model.setMode(mode) } })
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

    private func handle(_ event: DiffWebEvent) {
        if event.type == "comments", let comments = event.comments { model.updateComments(comments) }
    }

    private func publish() async {
        guard let url = await model.publish() else { return }
        publishedURL = url
        showingPublished = true
    }

    private func discard(_ options: Publishing.DiscardOptions) {
        Task {
            if await model.discard(options) { dismiss() }
        }
    }
}

private struct TitleBodySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var title: String
    @State var bodyText: String
    let onSave: (String, String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Title and description").font(.headline)
            TextField("Title", text: $title)
            TextEditor(text: $bodyText)
                .font(.body.monospaced())
                .frame(minHeight: 260)
                .border(.separator)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Save") { onSave(title, bodyText); dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 640)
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
                Button("Send") { Task { if await model.sendReview() { dismiss() } } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isBusy)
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
        let count = model.comments.count
        let comments = count == 1 ? "1 line comment" : "\(count) line comments"
        let session = liveSession.map { "goes to live session \($0.displayName)" }
            ?? "no live session, so it will be copied to the clipboard"
        return "\(comments) · \(session). Overall comment:"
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
                Text("Removes the PRDesk record and your unsent comments.").foregroundStyle(.secondary)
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
