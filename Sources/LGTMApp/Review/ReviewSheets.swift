import SwiftUI

/// Sends the review to Claude, or for a PR submits it on GitHub: an overall note, then where it goes and what it carries.
struct SendReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(PRPoller.self) private var poller
    let model: ReviewModel
    var initialVerdict = ConversationMutation.ReviewEvent.comment
    @State private var overall = ""
    @State private var showingPreview = false
    @State private var liveSession: LiveSession?
    @State private var t3Thread: String?
    @State private var verdict = ConversationMutation.ReviewEvent.comment
    @State private var confirmingChanges = false

    var body: some View {
        let destination = model.destination
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(destination == .claude ? "Send review to Claude" : "Submit review on GitHub").font(.headline)
                Spacer()
                if model.canSubmitToGitHub {
                    DestinationPicker(model: model)
                }
            }
            Text(summary(destination)).foregroundStyle(.secondary)
            if destination == .github { verdictPicker } else { accessToggle }
            TextEditor(text: $overall)
                .font(.body)
                .frame(minHeight: 120)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(.background.secondary, in: .rect(cornerRadius: 6))
                .overlay(alignment: .topLeading) {
                    if overall.isEmpty {
                        Text(destination == .claude ? "Overall comment" : "Summary (Markdown)")
                            .foregroundStyle(.tertiary)
                            .padding(9)
                            .allowsHitTesting(false)
                    }
                }
                .onChange(of: overall) { model.updateOverallComment(overall) }
            if destination == .claude {
                DisclosureGroup("Message preview", isExpanded: $showingPreview) {
                    ScrollView {
                        Text(model.formattedReview() ?? "")
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 220)
                }
            } else {
                commentList
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button(destination.sendTitle) { send(destination) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isSending || (destination == .github && !canSubmit))
                    // The summary editor keeps Return for new lines, so ⌘↩ sends from inside it.
                    .background {
                        Button("") { send(destination) }
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(model.isSending || (destination == .github && !canSubmit))
                            .opacity(0)
                            .accessibilityHidden(true)
                    }
            }
        }
        .padding(20)
        .frame(width: 640)
        .onAppear {
            overall = model.draft.overallComment
            liveSession = model.context.flatMap { try? LiveSessionRegistry.deliverableSession(for: $0) }
            t3Thread = model.deliveryThreadId
            verdict = DebugUI.reviewVerdict.flatMap(ConversationMutation.ReviewEvent.init(rawValue:)) ?? initialVerdict
        }
        .confirmationDialog("Request changes?", isPresented: $confirmingChanges) {
            Button("Request Changes", role: .destructive) { submit() }
        } message: {
            Text("The author has to address your review before the pull request can merge.")
        }
    }

    /// Fixes or answers only; defaults to fixes on the user's own work and answers on someone else's PR.
    private var accessToggle: some View {
        Toggle("Let Claude make changes", isOn: Binding(
            get: { model.claudeAccess == .edit }, set: { model.setClaudeAccess($0 ? .edit : .readOnly) }))
            .help("On: Claude fixes what the comments ask with new commits. Off: Claude only answers, without touching the code.")
    }

    /// GitHub's three review kinds; the author of a PR can only comment on it.
    private var verdictPicker: some View {
        let canJudge = model.conversation.conversation?.can.review ?? true
        return Picker("Review", selection: $verdict) {
            Text("Comment").tag(ConversationMutation.ReviewEvent.comment)
            Text("Approve").tag(ConversationMutation.ReviewEvent.approve).selectionDisabled(!canJudge)
            Text("Request changes").tag(ConversationMutation.ReviewEvent.requestChanges).selectionDisabled(!canJudge)
        }
        .pickerStyle(.radioGroup)
        .horizontalRadioGroupLayout()
        .help(canJudge ? "" : "GitHub doesn't let the author approve or request changes on their own pull request.")
    }

    /// The line comments that become the review's threads, where GitHub will show them.
    private var commentList: some View {
        let pending = model.draft.pendingComments
        return ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(pending) { comment in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: DraftReviewThread(comment) == nil ? "exclamationmark.triangle" : "text.bubble")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(comment.location).font(.caption.monospaced()).foregroundStyle(.secondary)
                            Text(comment.text).lineLimit(2)
                        }
                    }
                }
                if pending.isEmpty {
                    Text("No line comments: the review is only the summary.").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: min(CGFloat(max(pending.count, 1)) * 40 + 4, 180))
        .font(.callout)
    }

    private var canSubmit: Bool {
        verdict == .approve || !model.draft.pendingComments.isEmpty || !overall.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func send(_ destination: ReviewDestination) {
        switch destination {
        case .claude:
            dismiss()
            Task { await model.sendReview() }
        case .github:
            if verdict == .requestChanges { confirmingChanges = true } else { submit() }
        }
    }

    private func submit() {
        dismiss()
        let verdict = verdict
        Task {
            // The sidebar's status comes from the PR list, which otherwise waits for the next poll.
            if await model.submitGitHubReview(event: verdict) { await poller.refresh() }
        }
    }

    private func summary(_ destination: ReviewDestination) -> String {
        let comments = model.draft.pendingComments.count
        let replies = model.draft.pendingFollowUps.count
        let commentText = comments == 1 ? "1 new comment" : "\(comments) new comments"
        guard destination == .claude else {
            let target = model.pullRequestRef.map { "\($0.repo)#\($0.number)" } ?? "the pull request"
            let queued = replies > 0 ? " Replies to Claude’s threads stay queued for Claude." : ""
            return "\(commentText) · posted on \(target) as a review, on the lines you commented.\(queued)"
        }
        var parts = [commentText]
        if replies > 0 { parts.append(replies == 1 ? "1 reply" : "\(replies) replies") }
        return "\(parts.joined(separator: ", ")) · \(claudeDestination). Overall comment:"
    }

    private var claudeDestination: String {
        if let t3Thread { return "goes to T3 thread \(t3Thread)" }
        if let liveSession { return "goes to live session \(liveSession.displayName)" }
        if AgentApp.preferred == .claude, let sessionId = model.deliverySessionId ?? model.context?.sessionId {
            return "resumes session \(sessionId.prefix(8)) in the background"
        }
        return AgentApp.preferred == .t3 ? "starts a new T3 thread" : "starts a new background Claude session"
    }
}

/// Claude or GitHub for a PR's new line comments; the choice sticks for the review.
struct DestinationPicker: View {
    let model: ReviewModel

    var body: some View {
        HStack(spacing: 6) {
            Text("Send to")
                .foregroundStyle(.secondary)
                .padding(.leading, 8)
            Picker("Send to", selection: Binding(get: { model.destination }, set: { model.setDestination($0) })) {
                ForEach(ReviewDestination.allCases) { destination in
                    Text(destination.title).tag(destination)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        // No fixedSize: it left AppKit's toolbar slot 18pt narrower than the item, overlapping the Send button.
        .help("Where your new comments go: the Claude session on this branch, or GitHub as a pull request review")
    }
}

/// Discards a trial (optionally its worktree and branch) or a PR's unsent comments (optionally closing it).
struct DiscardSheet: View {
    @Environment(\.dismiss) private var dismiss
    let context: ReviewContext
    let onDiscard: (Publishing.DiscardOptions) -> Void
    @State private var options: Publishing.DiscardOptions

    /// A trial's worktree and branch go with it by default; deleting a branch in the main checkout switches it to the base.
    init(context: ReviewContext, onDiscard: @escaping (Publishing.DiscardOptions) -> Void) {
        self.context = context
        self.onDiscard = onDiscard
        let ownWorktree = context.trial.map(Publishing.hasSeparateWorktree) ?? false
        _options = State(initialValue: Publishing.DiscardOptions(removeWorktree: ownWorktree, deleteBranch: context.trial != nil))
    }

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
                if options.deleteBranch && !Publishing.hasSeparateWorktree(trial) {
                    Text("Switches \(trial.worktreePath) to \(context.baseBranch) first if it's on \(trial.branch).")
                        .font(.caption).foregroundStyle(.secondary)
                }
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
