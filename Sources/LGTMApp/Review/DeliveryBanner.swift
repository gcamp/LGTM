import SwiftUI

/// The prominent strip above a review saying where the last send went and what Claude is doing with it.
struct DeliveryBanner: View {
    let model: ReviewModel
    let phase: DeliveryPhase
    let showLog: () -> Void
    @Environment(ClaudeHealthMonitor.self) private var health: ClaudeHealthMonitor?

    var body: some View {
        HStack(spacing: 10) {
            icon.bannerIcon()
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.semibold))
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
                if let warning = health?.report?.warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                        .help("See Settings › Claude Code")
                }
            }
            Spacer(minLength: 8)
            actions
        }
        .bannerStrip(tint)
    }

    @ViewBuilder private var icon: some View {
        switch phase {
        case .sending: ProgressView().controlSize(.small)
        case .live: Image(systemName: "paperplane.fill").foregroundStyle(tint)
        case .background(let state) where state == .working || state == nil:
            ProgressView().controlSize(.small)
        case .background(let state) where state == .blocked:
            Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(tint)
        case .background: Image(systemName: "moon.zzz.fill").foregroundStyle(tint)
        case .replied: Image(systemName: "text.bubble.fill").foregroundStyle(tint)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(tint)
        }
    }

    private var title: String {
        switch phase {
        case .sending(.claude): "Sending review to Claude…"
        case .sending(.github): "Submitting review on GitHub…"
        case .live(let name): "Sent to live session \(name)"
        case .background(let state):
            switch state {
            case nil, .working?: "Claude is working in the background"
            case .blocked?: "Claude is waiting for input in the background"
            case .idle?: "Claude finished in the background"
            case .gone?: "The background session ended"
            }
        case .replied(let count): count == 1 ? "Claude replied" : "Claude replied \(count) times"
        case .failed: "Couldn't deliver the review to Claude"
        }
    }

    private var detail: String? {
        switch phase {
        case .sending:
            return nil
        case .failed(let reason):
            return "\(reason). The review is on the clipboard: paste it into a Claude session, then Mark as Sent."
        case .background(let state):
            let origin = origin(resumed: model.draft.delivery?.run?.resumed == true)
            if let problem = model.backgroundProblem { return "\(origin). \(problem)" }
            if state == .blocked {
                return "\(origin). \(model.deliveryApp.answerHint(jobId: model.deliveryJobId ?? ""))\(autoModeHint)"
            }
            if state == .idle || state == .gone { return "\(origin). No reply on the comments yet.\(autoModeHint)" }
            return "\(origin). Replies appear on the comments.\(autoModeHint)"
        case .live:
            if model.backgroundState == .blocked { return "Claude is waiting for input." }
            return "Replies will appear on the comments."
        case .replied:
            if model.backgroundState == .working { return "Replies are on the comments; Claude is still working." }
            return "Replies are on the comments."
        }
    }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 8) {
            if case .failed = phase {
                Button("Try Again") { Task { await model.sendReview() } }
                Button("Mark as Sent") { model.markFailedReviewSent() }
            } else if !phase.isSending, model.deliverySessionId != nil || model.deliveryApp == .t3 {
                // The desktop app can't open a session while its background job runs; T3 opens a thread any time.
                if model.backgroundState?.isActive != true || model.deliveryApp == .t3 {
                    Button(model.deliveryApp.openTitle) { Task { await model.showInAgentApp() } }
                        .help(model.deliveryApp.openHelp)
                }
                if model.deliverySessionId != nil {
                    Button("Show Log", action: showLog)
                        .help("What Claude has been doing in the session")
                }
            }
            if !phase.isSending {
                Button("Dismiss", systemImage: "xmark") { model.dismissDelivery() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
        }
        .controlSize(.small)
    }

    /// A new T3 thread started without LGTM's connection runs supervised.
    private var autoModeHint: String {
        guard model.deliveryApp == .t3, model.draft.delivery?.run?.resumed == false, !T3ConnectionModel.shared.isConnected
        else { return "" }
        return " \(T3ConnectionModel.autoModeHint)"
    }

    /// Where the delivery went, for a background one.
    private func origin(resumed: Bool) -> String {
        switch (model.deliveryApp, resumed) {
        case (.t3, true): "Sent to T3 thread"
        case (.t3, false): "Started a new T3 thread"
        case (.claude, true): "Resumed session \(model.deliverySessionId?.prefix(8) ?? "")"
        case (.claude, false): "Started a new session"
        }
    }

    private var tint: Color {
        switch phase {
        case .sending, .live: .accentColor
        case .background(let state): state == .blocked ? .orange : .accentColor
        case .replied: .green
        case .failed: .red
        }
    }
}

/// The session's recent conversation, read from its transcript and refreshed while open.
struct SessionLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    let sessionId: String
    @State private var entries: [SessionLog.Entry] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Session \(sessionId.prefix(8))").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if entries.isEmpty {
                            Text("No transcript yet.").foregroundStyle(.secondary)
                        }
                        ForEach(entries) { entry in
                            SessionLogRow(entry: entry).id(entry.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .onChange(of: entries.last?.id) { _, last in
                    if let last { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
        }
        .padding(20)
        .frame(width: 760, height: 560)
        .task {
            while !Task.isCancelled {
                entries = SessionLog.entries(sessionId: sessionId)
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

private struct SessionLogRow: View {
    let entry: SessionLog.Entry

    var body: some View {
        switch entry.role {
        case .tool:
            Text(entry.text).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(4)
        case .user:
            Text(entry.text).font(.callout).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: .rect(cornerRadius: 6)).lineLimit(12)
        case .assistant:
            Text(AttributedString(inlineMarkdown: entry.text)).font(.callout)
        }
    }
}
