import SwiftUI

/// Review status and suggested actions shared by Conversation and Changes.
struct ReviewActionBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppStore.self) private var store
    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(\.openWindow) private var openWindow
    let model: ReviewModel

    /// Runs the first suggested action, whose tooltip shows this shortcut.
    static let shortcut = KeyboardShortcut("k", modifiers: [.command, .shift])
    static let shortcutHint = "⇧⌘K"

    /// The action the shortcut runs: the bar's first button, while the bar offers its buttons.
    static func shortcutAction(for model: ReviewModel, store: AppStore, quickActions: QuickActionRunner) -> QuickAction? {
        guard store.quickActionSubject(for: model.target) != nil, quickActions.activeRun(for: model.target) == nil,
              !quickActions.isBusy(model.target)
        else { return nil }
        let work = ReviewWork(conversation: model.conversation.conversation, handleable: store.handleablePR(model.target) != nil)
        return work.suggestions.first
    }

    var body: some View {
        let conversation = model.conversation.conversation
        let handleable = store.handleablePR(model.target)
        let handled = handleable?.handled == true
        let work = ReviewWork(conversation: conversation, handleable: handleable != nil)
        // Merging lives in the conversation's status box, so the bar only reports work to do.
        if work.isShown {
            let run = quickActions.activeRun(for: model.target)
            let busy = quickActions.isBusy(model.target)
            let canSuggest = store.quickActionSubject(for: model.target) != nil
            HStack(spacing: 8) {
                GlyphImage(icon(work, handled: handled))
                    .foregroundStyle(tint(work, handled: handled))
                Text(summary(work, handled: handled))
                    .font(.callout.weight(.medium))
                if run != nil || busy || canSuggest || handleable != nil {
                    Divider().frame(height: 14)
                }
                if let run {
                    ProgressView().controlSize(.small)
                    Text(run.action.runningLabel).foregroundStyle(.secondary)
                } else if busy {
                    ProgressView().controlSize(.small)
                    Text("Starting…").foregroundStyle(.secondary)
                } else if canSuggest {
                    ForEach(work.suggestions) { quickActionButton($0, showsShortcut: $0 == work.suggestions.first) }
                }
                if let handleable { HandledButton(pr: handleable) }
            }
            .controlSize(.small)
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background(Color(hex: colorScheme == .dark ? "151b23" : "f6f8fa") ?? .clear)
            .overlay(alignment: .bottom) { Divider() }
        }
    }

    private func quickActionButton(_ action: QuickAction, showsShortcut: Bool) -> some View {
        let shortcut = showsShortcut ? " (\(Self.shortcutHint))" : ""
        return Button(action == .addressReviews ? "Address with Claude" : action.suggestionTitle) {
            let editsPrompt = NSEvent.modifierFlags.contains(.option)
            quickActions.trigger(action, on: model.target, store: store, editsPrompt: editsPrompt, openWindow: openWindow)
        }
        .foregroundStyle(Color.accentColor)
        .modifier(BannerHint(text: "\(action.suggestionTitle)\(shortcut). Option-click to edit the prompt first."))
    }

    private func summary(_ work: ReviewWork, handled: Bool) -> String {
        var parts: [String] = []
        if work.approved { parts.append("Approved") }
        if work.changesRequested || work.handleable { parts.append(handled ? "Changes requested, handled" : "Changes requested") }
        let unresolved = work.unresolvedThreads
        if unresolved > 0 { parts.append(unresolved == 1 ? "1 unresolved thread" : "\(unresolved) unresolved threads") }
        if work.ciFailing { parts.append("CI failing") }
        if work.conflicts { parts.append("Conflicts with the base branch") }
        return parts.joined(separator: " · ")
    }

    private func icon(_ work: ReviewWork, handled: Bool) -> String {
        if work.conflicts { return Octicon.gitMerge.symbol }
        if work.ciFailing { return Glyph(section: .ciFailing).symbol }
        if !work.needsReviewWork { return "checkmark.seal.fill" }
        return handled ? "checkmark.circle.fill" : Glyph(section: .changesRequested).symbol
    }

    private func tint(_ work: ReviewWork, handled: Bool) -> Color {
        if work.conflicts { return .orange }
        if work.ciFailing { return Glyph(section: .ciFailing).color }
        if !work.needsReviewWork { return .statusGreen }
        return handled ? .secondary : Glyph(section: .changesRequested).color
    }
}

/// What GitHub refused when the user last acted on the conversation, over the page until dismissed.
struct ConversationErrorBanner: View {
    let model: ConversationModel

    var body: some View {
        if let error = model.actionError {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .bannerIcon()
                Text(error)
                    .font(.callout)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button("Dismiss") { model.actionError = nil }
            }
            .controlSize(.small)
            .bannerStrip(.red, dense: true)
        }
    }
}

/// The Conversation view's inspector: merge state, checks, reviewers, assignees, labels and the project's notes.
struct ConversationInspector: View {
    @Environment(AppStore.self) private var store
    let model: ReviewModel

    var body: some View {
        InspectorPane {
            if let conversation = model.conversation.conversation {
                InspectorSection("Status") { StatusRows(conversation: conversation) }
                if !conversation.isIssue { ActivitySection(conversation: conversation) }
                ChecksSection(conversation: conversation)
                ReviewersSection(model: model)
                AssigneesSection(model: model.conversation, repo: model.pullRequestRef?.repo)
                LabelsSection(model: model.conversation, repo: model.pullRequestRef?.repo)
            } else if let error = model.conversation.errorMessage {
                Text(error).font(.callout).foregroundStyle(.secondary).padding(.vertical, 12)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 24)
            }
            if let project = store.project(for: model.target) {
                ProjectNotesSection(project: project, target: model.target)
            }
        }
        .waitTelemetry(
            .conversation, subject: model.pullRequestRef?.waitSubject, ready: model.conversation.conversation != nil,
            failed: model.conversation.errorMessage != nil, loading: model.conversation.loadingFor,
            loadedBy: model.conversation.loadedBy)
    }
}

/// Failing and running checks are listed; passed and skipped ones fold into one row.
struct ChecksSection: View {
    let conversation: PRConversation
    @State private var showsPassedChecks = false

    var body: some View {
        let quiet = conversation.checks.filter { $0.state == .passed || $0.state == .skipped }
        let shown = conversation.checks.filter { $0.state == .failed || $0.state == .pending }
        InspectorSection("Checks", count: conversation.checks.count) {
            if conversation.checks.isEmpty {
                InspectorPlaceholder("No checks")
            }
            ForEach(shown, id: \.self) { CheckRow(check: $0) }
            if !quiet.isEmpty {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { showsPassedChecks.toggle() }
                } label: {
                    quietSummary(quiet)
                }
                .buttonStyle(.plain)
                .help(showsPassedChecks ? "Hide passed and skipped checks" : "Show passed and skipped checks")
                if showsPassedChecks {
                    ForEach(quiet, id: \.self) { CheckRow(check: $0) }
                }
            }
        }
    }

    private func quietSummary(_ quiet: [CheckEntry]) -> some View {
        let passed = quiet.count { $0.state == .passed }
        let skipped = quiet.count - passed
        return HStack(spacing: InspectorMetrics.spacing) {
            GlyphImage(passed > 0 ? "checkmark.circle.fill" : "minus.circle")
                .foregroundStyle(passed > 0 ? Color.statusGreen : Color.secondary)
                .frame(width: InspectorMetrics.icon)
            Text([passed > 0 ? "\(passed) passed" : nil, skipped > 0 ? "\(skipped) skipped" : nil].compactMap { $0 }.joined(separator: ", "))
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(showsPassedChecks ? 90 : 0))
            Spacer(minLength: 0)
        }
        .contentShape(.rect)
    }
}

/// The labels, with add and remove when GitHub lets the viewer label.
struct LabelsSection: View {
    let model: ConversationModel
    let repo: String?
    @State private var showsPicker = DebugUI.showsLabelPicker

    var body: some View {
        if let conversation = model.conversation, let repo, !conversation.labels.isEmpty || conversation.can.label {
            InspectorSection("Labels", headerAction: conversation.can.label ? { showsPicker.toggle() } : nil) {
                if conversation.can.label, showsPicker {
                    LabelPicker(repo: repo, applied: Set(conversation.labels.compactMap(\.id))) { label in
                        toggle(label, in: conversation)
                    } close: {
                        showsPicker = false
                    }
                }
                if conversation.labels.isEmpty {
                    InspectorPlaceholder("None yet")
                }
                FlowLayout(spacing: 5) {
                    ForEach(conversation.labels, id: \.name) { label in
                        LabelChip(label: label)
                            .help(label.description ?? label.name)
                            .contextMenu {
                                if conversation.can.label, label.id != nil {
                                    Button("Remove Label") { toggle(label, in: conversation) }
                                }
                            }
                    }
                }
            } accessory: {
                if conversation.can.label {
                    InspectorPickerButton(title: "Edit Labels", systemImage: "gearshape", isOpen: $showsPicker)
                }
            }
        }
    }

    private func toggle(_ label: PRLabel, in conversation: PRConversation) {
        let applied = conversation.labels.contains { $0.id == label.id }
        let mutation: ConversationMutation = applied
            ? .removeLabel(subjectId: conversation.id, label: label) : .addLabel(subjectId: conversation.id, label: label)
        Task { _ = await model.perform([mutation]) }
    }
}

/// Who the PR or issue is assigned to, with assign and unassign when GitHub allows.
struct AssigneesSection: View {
    let model: ConversationModel
    let repo: String?
    @State private var showsPicker = false

    var body: some View {
        if let conversation = model.conversation, let repo {
            InspectorSection("Assignees", headerAction: conversation.can.assign ? { showsPicker.toggle() } : nil) {
                if conversation.can.assign, showsPicker {
                    AssigneePicker(repo: repo, assigned: Set(conversation.assignees.map(\.login))) { user in
                        toggle(user, in: conversation)
                    } close: {
                        showsPicker = false
                    }
                }
                if conversation.assignees.isEmpty {
                    HStack(spacing: 0) {
                        InspectorPlaceholder("No one")
                        if conversation.can.assign, conversation.id.isEmpty == false {
                            InspectorPlaceholder(" – ")
                            Button("assign yourself") { Task { await assignViewer(conversation, repo: repo) } }
                                .buttonStyle(.link)
                        }
                    }
                }
                ForEach(conversation.assignees, id: \.login) { user in
                    InspectorHoverRow {
                        ReviewerAvatar(url: user.avatarURL, isTeam: false, size: InspectorMetrics.icon)
                        Text(user.login).lineLimit(1).truncationMode(.middle)
                    } controls: {
                        if conversation.can.assign, user.id != nil {
                            RemoveButton(help: "Unassign \(user.login)") { toggle(user, in: conversation) }
                        }
                    }
                }
            } accessory: {
                if conversation.can.assign {
                    InspectorPickerButton(title: "Edit Assignees", systemImage: "gearshape", isOpen: $showsPicker)
                }
            }
        }
    }

    private func toggle(_ user: GitHubActor, in conversation: PRConversation) {
        let assigned = conversation.assignees.contains { $0.login == user.login }
        let mutation: ConversationMutation = assigned
            ? .removeAssignee(subjectId: conversation.id, user: user) : .addAssignee(subjectId: conversation.id, user: user)
        Task { _ = await model.perform([mutation]) }
    }

    private func assignViewer(_ conversation: PRConversation, repo: String) async {
        do {
            guard let viewer = try await ConversationClient.assignable(repo: repo, query: conversation.viewer)
                .first(where: { $0.login == conversation.viewer })
            else { return }
            toggle(viewer, in: conversation)
        } catch {
            model.actionError = "Couldn't assign you: \(error.userMessage)"
        }
    }
}

/// A label as GitHub draws it: solid with black or white text in light mode, tinted in dark mode.
struct LabelChip: View {
    let label: PRLabel
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let color = Color(hex: label.color) ?? .secondary
        let dark = colorScheme == .dark
        Text(label.name)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(dark ? color.mix(with: .white, by: 0.45) : (Color.isLight(hex: label.color) ? .black : .white))
            .padding(.horizontal, 7)
            .padding(.vertical, 1.5)
            .background(dark ? color.opacity(0.18) : color, in: .capsule)
            .overlay(Capsule().strokeBorder(dark ? color.opacity(0.3) : .clear, lineWidth: 1))
    }
}

/// The inspector rows' trailing remove control.
struct RemoveButton: View {
    let help: String
    let action: () -> Void

    var body: some View {
        Button("Remove", systemImage: "xmark", action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .help(help)
    }
}

/// The repo's labels with the applied ones checked; each click adds or removes one on GitHub.
struct LabelPicker: View {
    let repo: String
    let applied: Set<String>
    let toggle: (PRLabel) -> Void
    let close: () -> Void
    @State private var labels: [PRLabel] = []
    @State private var query = ""
    @State private var isLoading = true
    @State private var error: String?

    var body: some View {
        let shown = labels.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
        ChecklistPicker(
            prompt: "Filter labels", query: $query, isLoading: isLoading, isEmpty: shown.isEmpty, empty: error ?? "No labels match.",
            close: close
        ) {
            ForEach(shown, id: \.name) { label in
                ChecklistRow(checked: label.id.map(applied.contains) ?? false) {
                    toggle(label)
                } content: {
                    Circle().fill(Color(hex: label.color) ?? .secondary).frame(width: 12, height: 12)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(label.name).fontWeight(.medium)
                        if let description = label.description, !description.isEmpty {
                            Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            }
        }
        .task {
            do {
                labels = try await GitHubWork.$surface.withValue(.labels) { try await ConversationClient.labels(repo: repo) }
            } catch {
                self.error = error.userMessage
            }
            isLoading = false
        }
        .waitTelemetry(.labels, subject: repo, ready: !isLoading && error == nil, failed: error != nil)
    }
}

/// People who can be assigned, the viewer first; each click assigns or unassigns on GitHub.
struct AssigneePicker: View {
    let repo: String
    let assigned: Set<String>
    let toggle: (GitHubActor) -> Void
    let close: () -> Void
    @State private var users: [GitHubActor] = []
    @State private var query = ""
    @State private var isLoading = true

    var body: some View {
        ChecklistPicker(
            prompt: "Search people", query: $query, isLoading: isLoading, isEmpty: users.isEmpty, empty: "No one matches.", close: close
        ) {
            ForEach(users, id: \.login) { user in
                ChecklistRow(checked: assigned.contains(user.login)) {
                    toggle(user)
                } content: {
                    ReviewerAvatar(url: user.avatarURL, isTeam: false, size: 20)
                    Text(user.login).fontWeight(.medium)
                }
            }
        }
        .task(id: query) { await search() }
        // Only the first list counts: a search's results can't be loaded ahead.
        .waitTelemetry(.assignees, subject: repo, ready: !isLoading || !users.isEmpty)
    }

    private func search() async {
        if !users.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
        guard !Task.isCancelled else { return }
        isLoading = true
        let repo = repo, query = query
        let found = (try? await GitHubWork.$surface.withValue(.assignees) {
            try await ConversationClient.assignable(repo: repo, query: query)
        }) ?? []
        if !Task.isCancelled {
            users = found
            isLoading = false
        }
    }
}

/// An inline list of checkable rows under a search field, opened under its section's header.
struct ChecklistPicker<Rows: View>: View {
    let prompt: String
    @Binding var query: String
    let isLoading: Bool
    let isEmpty: Bool
    let empty: String
    let close: () -> Void
    @ViewBuilder let rows: Rows
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(prompt, text: $query)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onKeyPress(.escape) {
                        close()
                        return .handled
                    }
                if isLoading { ProgressView().controlSize(.small) }
            }
            .padding(10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    rows
                }
                .padding(.vertical, 4)
                if isEmpty && !isLoading {
                    Text(empty)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
            .frame(maxHeight: 260)
            .fixedSize(horizontal: false, vertical: true)
        }
        .inspectorPicker()
        .task { focused = true }
    }
}

struct ChecklistRow<Content: View>: View {
    let checked: Bool
    let action: () -> Void
    @ViewBuilder let content: Content
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .opacity(checked ? 1 : 0)
                    .frame(width: 12)
                content
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovered ? Color.accentColor.opacity(0.15) : .clear, in: .rect(cornerRadius: 6))
            .padding(.horizontal, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}

struct StatusRows: View {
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
        HStack(spacing: InspectorMetrics.spacing) {
            GlyphImage(symbol).foregroundStyle(color).frame(width: InspectorMetrics.icon)
            Text(title)
        }
    }

    private var stateTitle: String {
        switch conversation.state {
        case "MERGED": "Merged"
        case "CLOSED" where conversation.stateReason == "NOT_PLANNED": "Closed as not planned"
        case "CLOSED": conversation.isIssue ? "Closed as completed" : "Closed"
        default: conversation.isDraft ? "Draft" : "Open"
        }
    }

    private var stateSymbol: String {
        switch conversation.state {
        case "MERGED": Octicon.gitMerge.symbol
        case "CLOSED" where conversation.isIssue: (conversation.stateReason == "NOT_PLANNED" ? Octicon.skip : .issueClosed).symbol
        case "CLOSED": Octicon.gitPullRequestClosed.symbol
        default: (conversation.isDraft ? Octicon.gitPullRequestDraft : conversation.isIssue ? .issueOpened : .gitPullRequest).symbol
        }
    }

    private var stateColor: Color {
        switch conversation.state {
        case "MERGED": .purple
        case "CLOSED" where conversation.isIssue: conversation.stateReason == "NOT_PLANNED" ? .secondary : .purple
        case "CLOSED": .red
        default: conversation.isDraft ? .secondary : .statusGreen
        }
    }

    private var mergeStatus: (String, String, Color)? {
        let blocked = conversation.blockedBelow.map(\.number)
        return switch conversation.mergeStateStatus {
        case "CLEAN" where !blocked.isEmpty, "HAS_HOOKS" where !blocked.isEmpty, "UNSTABLE" where !blocked.isEmpty:
            (PullRequestStack.blockedLabel(blocked), "lock", .secondary)
        case "CLEAN": ("Ready to merge", "checkmark.circle", .statusGreen)
        case "BEHIND": ("Behind the base branch", "arrow.down.circle", .orange)
        case "BLOCKED": ("Merging is blocked", "lock", .secondary)
        case "UNSTABLE": ("Some checks are not passing", "exclamationmark.circle", .orange)
        case "UNKNOWN": ("Checking mergeability…", "clock", .secondary)
        default: nil
        }
    }

    private var reviewDecision: (String, String, Color)? {
        switch conversation.reviewDecision {
        case "APPROVED": ("Approved", "checkmark.seal.fill", .statusGreen)
        case "CHANGES_REQUESTED": ("Changes requested", "exclamationmark.bubble.fill", .red)
        case "REVIEW_REQUIRED": ("Review required", "person.badge.clock", .secondary)
        default: nil
        }
    }
}

private struct CheckRow: View {
    let check: CheckEntry

    var body: some View {
        HStack(spacing: InspectorMetrics.spacing) {
            GlyphImage(symbol).foregroundStyle(color).frame(width: InspectorMetrics.icon)
            if let url = check.url.flatMap(URL.init(string:)) {
                Link(check.name, destination: url).lineLimit(1).truncationMode(.middle)
            } else {
                Text(check.name).lineLimit(1).truncationMode(.middle)
            }
        }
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
        case .passed: .statusGreen
        case .skipped: .secondary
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

    /// GitHub's test for black text on a label: its perceived lightness is over 0.453.
    static func isLight(hex: String) -> Bool {
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return true }
        let (r, g, b) = (Double((value >> 16) & 0xFF), Double((value >> 8) & 0xFF), Double(value & 0xFF))
        return (r * 0.2126 + g * 0.7152 + b * 0.0722) / 255 > 0.453
    }
}
