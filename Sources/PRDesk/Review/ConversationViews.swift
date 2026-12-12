import SwiftUI

/// Above the conversation: what is waiting on the user (review feedback, failing CI) and the Claude actions for it.
struct ConversationActionBar: View {
    @Environment(AppStore.self) private var store
    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(\.openWindow) private var openWindow
    let model: ReviewModel

    var body: some View {
        let conversation = model.conversation.conversation
        let handleable = store.handleablePR(model.target)
        let unresolved = conversation?.unresolvedThreads ?? 0
        let needsReviewWork = unresolved > 0 || conversation?.hasChangesRequested == true || handleable != nil
        let ciFailing = conversation?.checksFailing == true
        if needsReviewWork || ciFailing {
            HStack(spacing: 10) {
                Image(systemName: icon(handled: handleable?.handled == true, ciFailing: ciFailing))
                    .foregroundStyle(tint(handled: handleable?.handled == true, ciFailing: ciFailing))
                    .font(.title3)
                    .frame(width: 22)
                Text(summary(conversation, handled: handleable?.handled == true, ciFailing: ciFailing))
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let run = quickActions.activeRun(for: model.target) {
                    ProgressView().controlSize(.small)
                    Text(run.action.runningLabel).foregroundStyle(.secondary)
                } else {
                    if needsReviewWork { quickActionButton(.addressReviews, title: "Address Review Comments with Claude") }
                    if ciFailing { quickActionButton(.fixCI, title: "Fix CI with Claude") }
                }
                if let handleable { handledButton(handleable) }
            }
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(tint(handled: handleable?.handled == true, ciFailing: ciFailing).opacity(0.12))
            .overlay(alignment: .bottom) { Divider() }
            .background(.bar)
        }
    }

    @ViewBuilder private func quickActionButton(_ action: QuickAction, title: String) -> some View {
        if store.quickActionSubject(for: model.target) != nil {
            Button(title, systemImage: action.symbol) {
                openWindow(id: QuickActionWindow.id, value: QuickActionRequest(action: action, target: model.target))
                NSApp.activate()
            }
            .help("Review the prompt, then start a background Claude session")
        }
    }

    @ViewBuilder private func handledButton(_ pr: RemotePR) -> some View {
        if pr.handled {
            Button("Unmark as Handled") { store.setHandled(false, for: pr) }
                .help("Unmark as Handled (⇧⌘H)")
        } else {
            Button("Mark as Handled", systemImage: "checkmark.circle") { store.setHandled(true, for: pr) }
                .buttonStyle(.borderedProminent)
                .help("Mark as Handled (⇧⌘H)")
        }
    }

    private func summary(_ conversation: PRConversation?, handled: Bool, ciFailing: Bool) -> String {
        var parts: [String] = []
        if conversation?.hasChangesRequested == true || store.handleablePR(model.target) != nil {
            parts.append(handled ? "Changes requested, handled" : "Changes requested")
        }
        let unresolved = conversation?.unresolvedThreads ?? 0
        if unresolved > 0 { parts.append(unresolved == 1 ? "1 unresolved thread" : "\(unresolved) unresolved threads") }
        if ciFailing { parts.append("CI failing") }
        return parts.joined(separator: " · ")
    }

    private func icon(handled: Bool, ciFailing: Bool) -> String {
        if ciFailing { return Glyph(section: .ciFailing).symbol }
        return handled ? "checkmark.circle.fill" : Glyph(section: .changesRequested).symbol
    }

    private func tint(handled: Bool, ciFailing: Bool) -> Color {
        if ciFailing { return Glyph(section: .ciFailing).color }
        return handled ? .secondary : Glyph(section: .changesRequested).color
    }
}

/// The Conversation view's inspector: merge state, checks, reviewers, labels and the project's notes.
struct ConversationInspector: View {
    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    let model: ReviewModel
    @AppStorage("inspectorShowsProjectNotes") private var showsProjectNotes = true
    @State private var showsPassedChecks = false

    var body: some View {
        List {
            if let conversation = model.conversation.conversation {
                Section("Status") { StatusRows(conversation: conversation) }
                checks(conversation)
                reviewers(conversation)
                if !conversation.labels.isEmpty {
                    Section("Labels") {
                        ForEach(conversation.labels, id: \.name) { label in
                            Label {
                                Text(label.name)
                            } icon: {
                                Circle().fill(Color(hex: label.color) ?? .secondary).frame(width: 9, height: 9)
                            }
                        }
                    }
                }
            } else if let error = model.conversation.errorMessage {
                Text(error).font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
            if let project = store.project(for: model.target) {
                Section {
                    if showsProjectNotes { ProjectNotesPreview(project: project) }
                } header: {
                    HStack {
                        Button {
                            showsProjectNotes.toggle()
                        } label: {
                            Label("Project notes", systemImage: showsProjectNotes ? "chevron.down" : "chevron.right")
                        }
                        Spacer()
                        Button("Open Project") { hub.showProject(of: model.target) }
                            .help("Show the project page (⇧⌘N)")
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }

    /// Failing and running checks are listed; passed and skipped ones fold into one row.
    @ViewBuilder private func checks(_ conversation: PRConversation) -> some View {
        let quiet = conversation.checks.filter { $0.state == .passed || $0.state == .skipped }
        let shown = conversation.checks.filter { $0.state == .failed || $0.state == .pending }
        Section("Checks  \(conversation.checks.count)") {
            if conversation.checks.isEmpty {
                Text("No checks").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(shown, id: \.self) { CheckRow(check: $0) }
            if !quiet.isEmpty {
                DisclosureGroup(isExpanded: $showsPassedChecks) {
                    ForEach(quiet, id: \.self) { CheckRow(check: $0) }
                } label: {
                    let passed = quiet.count { $0.state == .passed }
                    let skipped = quiet.count - passed
                    Label(
                        [passed > 0 ? "\(passed) passed" : nil, skipped > 0 ? "\(skipped) skipped" : nil]
                            .compactMap { $0 }.joined(separator: ", "),
                        systemImage: passed > 0 ? "checkmark.circle.fill" : "minus.circle")
                    .foregroundStyle(passed > 0 ? Color.green : Color.secondary)
                }
            }
        }
    }

    @ViewBuilder private func reviewers(_ conversation: PRConversation) -> some View {
        Section("Reviewers") {
            if conversation.reviewers.isEmpty {
                Text("No reviewers").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(conversation.reviewers, id: \.reviewer.login) { entry in
                HStack(spacing: 6) {
                    Text(entry.reviewer.login).lineLimit(1)
                    if entry.reviewer.isBot { Text("bot").font(.caption2).foregroundStyle(.secondary) }
                    Spacer(minLength: 4)
                    let verdict = Verdict(entry.verdict)
                    Label(verdict.title, systemImage: verdict.symbol)
                        .labelStyle(.titleAndIcon)
                        .font(.caption)
                        .foregroundStyle(verdict.color)
                }
            }
        }
    }
}

private struct StatusRows: View {
    let conversation: PRConversation

    var body: some View {
        row(stateTitle, symbol: stateSymbol, color: stateColor)
        if conversation.state == "OPEN" {
            if conversation.mergeable == "CONFLICTING" {
                row("Conflicts with the base branch", symbol: "exclamationmark.triangle.fill", color: .orange)
            } else if let merge = mergeStatus {
                row(merge.0, symbol: merge.1, color: merge.2)
            }
        }
        if let decision = reviewDecision { row(decision.0, symbol: decision.1, color: decision.2) }
        if conversation.unresolvedThreads > 0 {
            let count = conversation.unresolvedThreads
            row(count == 1 ? "1 unresolved thread" : "\(count) unresolved threads", symbol: "text.bubble", color: .orange)
        }
    }

    private func row(_ title: String, symbol: String, color: Color) -> some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
        }
    }

    private var stateTitle: String {
        switch conversation.state {
        case "MERGED": "Merged"
        case "CLOSED": "Closed"
        default: conversation.isDraft ? "Draft" : "Open"
        }
    }

    private var stateSymbol: String {
        switch conversation.state {
        case "MERGED": "arrow.triangle.merge"
        case "CLOSED": "xmark.circle"
        default: conversation.isDraft ? "pencil.circle" : "arrow.triangle.pull"
        }
    }

    private var stateColor: Color {
        switch conversation.state {
        case "MERGED": .purple
        case "CLOSED": .red
        default: conversation.isDraft ? .secondary : .green
        }
    }

    private var mergeStatus: (String, String, Color)? {
        switch conversation.mergeStateStatus {
        case "CLEAN": ("Ready to merge", "checkmark.circle", .green)
        case "BEHIND": ("Behind the base branch", "arrow.down.circle", .orange)
        case "BLOCKED": ("Merging is blocked", "lock", .secondary)
        case "UNSTABLE": ("Some checks are not passing", "exclamationmark.circle", .orange)
        case "UNKNOWN": ("Checking mergeability…", "clock", .secondary)
        default: nil
        }
    }

    private var reviewDecision: (String, String, Color)? {
        switch conversation.reviewDecision {
        case "APPROVED": ("Approved", "checkmark.seal.fill", .green)
        case "CHANGES_REQUESTED": ("Changes requested", "exclamationmark.bubble.fill", .red)
        case "REVIEW_REQUIRED": ("Review required", "person.badge.clock", .secondary)
        default: nil
        }
    }
}

private struct CheckRow: View {
    let check: CheckEntry

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(color)
            if let url = check.url.flatMap(URL.init(string:)) {
                Link(check.name, destination: url).lineLimit(1).truncationMode(.middle)
            } else {
                Text(check.name).lineLimit(1).truncationMode(.middle)
            }
        }
        .font(.callout)
        .help(check.name)
    }

    private var symbol: String {
        switch check.state {
        case .failed: "xmark.circle.fill"
        case .pending: "clock.fill"
        case .passed: "checkmark.circle.fill"
        case .skipped: "minus.circle"
        }
    }

    private var color: Color {
        switch check.state {
        case .failed: .red
        case .pending: .orange
        case .passed: .green
        case .skipped: .secondary
        }
    }
}

/// A review state as the inspector shows it.
private struct Verdict {
    let title: String
    let symbol: String
    let color: Color

    init(_ state: String) {
        switch state {
        case "APPROVED": (title, symbol, color) = ("Approved", "checkmark", .green)
        case "CHANGES_REQUESTED": (title, symbol, color) = ("Changes requested", "exclamationmark.bubble", .red)
        case "REQUESTED": (title, symbol, color) = ("Requested", "clock", .orange)
        case "DISMISSED": (title, symbol, color) = ("Dismissed", "minus.circle", .secondary)
        default: (title, symbol, color) = ("Commented", "text.bubble", .secondary)
        }
    }
}

extension Color {
    /// A GitHub label color, "d73a4a".
    init?(hex: String) {
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}
