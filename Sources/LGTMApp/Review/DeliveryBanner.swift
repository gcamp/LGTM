import SwiftUI

/// The status strip above a review saying where the last send went and what Claude is doing with it.
struct DeliveryBanner: View {
    static let openShortcut = KeyboardShortcut("o", modifiers: [.command, .option])
    static let openShortcutHint = "⌥⌘O"

    let model: ReviewModel
    let phase: DeliveryPhase
    let showLog: () -> Void
    @Environment(ClaudeHealthMonitor.self) private var health: ClaudeHealthMonitor?

    var body: some View {
        if case .replied = phase, health?.report?.warning == nil {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    icon
                    Text(title).font(.callout.weight(.medium))
                }
                .modifier(ReplyHint(text: "Replies are on the review comments."))
                if model.backgroundState == .working {
                    ProgressView().controlSize(.mini).accessibilityLabel("Claude is still working")
                        .help("Claude is still working")
                }
                Divider().frame(height: 14)
                actions(compact: true).buttonStyle(.borderless)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))
        } else {
            statusBanner
        }
    }

    private var statusBanner: some View {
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
            actions()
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
        case .replied(let count): count == 1 ? "Claude replied" : "\(count) replies from Claude"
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
            return model.backgroundState == .working ? "Claude is still working." : nil
        }
    }

    private func actions(compact: Bool = false) -> some View {
        HStack(spacing: 8) {
            if case .failed = phase {
                Button("Try Again") { Task { await model.sendReview() } }
                Button("Mark as Sent") { model.markFailedReviewSent() }
            } else if !phase.isSending {
                if model.canShowInAgentApp {
                    Button(model.deliveryApp.openTitle) { Task { await model.showInAgentApp() } }
                        .modifier(ReplyHint(text: "\(model.deliveryApp.openHelp) (\(Self.openShortcutHint))", compact: compact))
                }
                if model.deliverySessionId != nil {
                    Button("Show Log", action: showLog)
                        .modifier(ReplyHint(text: "What Claude has been doing in the session", compact: compact))
                }
            }
            if !phase.isSending {
                Button("Dismiss", systemImage: "xmark") { model.dismissDelivery() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .modifier(ReplyHint(text: "Dismiss", compact: compact))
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

/// Borderless buttons on glass can lose their native tooltip.
private struct ReplyHint: ViewModifier {
    let text: String
    var compact = true
    @State private var hovered = false

    func body(content: Content) -> some View {
        if compact {
            content
                .contentShape(.rect)
                .onHover { hovered = $0 }
                .accessibilityHint(Text(text))
                .overlay(alignment: .bottom) {
                    if hovered {
                        Text(text)
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(.regularMaterial, in: .rect(cornerRadius: 6))
                            .fixedSize()
                            .allowsHitTesting(false)
                            .alignmentGuide(.bottom) { _ in -10 }
                    }
                }
        } else {
            content.help(text)
        }
    }
}
