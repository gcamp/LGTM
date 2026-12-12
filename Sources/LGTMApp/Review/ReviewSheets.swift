import SwiftUI

/// Sends the review to Claude: an overall note, a preview of the message, and where it will go.
struct SendReviewSheet: View {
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

/// Discards a trial (optionally its worktree and branch) or a PR's unsent comments (optionally closing it).
struct DiscardSheet: View {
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
