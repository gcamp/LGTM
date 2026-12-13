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
        let mergeable = store.mergeablePR(model.target)
        let merge = mergeable.flatMap { MergeOffer(pr: $0, conversation: conversation) }
        // With nothing else to report, the bar is about merging.
        let mergeOnly = needsReviewWork || ciFailing ? nil : merge
        if needsReviewWork || ciFailing || merge != nil {
            HStack(spacing: 10) {
                Image(systemName: mergeOnly.map { $0.ready ? "checkmark.circle.fill" : "arrow.triangle.merge" }
                    ?? icon(handled: handleable?.handled == true, ciFailing: ciFailing))
                    .foregroundStyle(mergeOnly.map(mergeTint) ?? tint(handled: handleable?.handled == true, ciFailing: ciFailing))
                    .bannerIcon()
                Text(mergeOnly?.summary ?? summary(conversation, handled: handleable?.handled == true, ciFailing: ciFailing))
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let run = quickActions.activeRun(for: model.target) {
                    ProgressView().controlSize(.small)
                    Text(run.action.runningLabel).foregroundStyle(.secondary)
                } else if quickActions.isBusy(model.target) {
                    ProgressView().controlSize(.small)
                    Text("Starting…").foregroundStyle(.secondary)
                } else {
                    if needsReviewWork { quickActionButton(.addressReviews, title: "Address Review Comments with Claude") }
                    if ciFailing { quickActionButton(.fixCI, title: "Fix CI with Claude") }
                }
                if let handleable { HandledButton(pr: handleable) }
                if let mergeable, let merge { mergeButton(mergeable, offer: merge) }
            }
            .controlSize(.small)
            .bannerStrip(mergeOnly.map(mergeTint) ?? tint(handled: handleable?.handled == true, ciFailing: ciFailing), dense: true)
        }
    }

    @ViewBuilder private func quickActionButton(_ action: QuickAction, title: String) -> some View {
        if store.quickActionSubject(for: model.target) != nil {
            Button(title, systemImage: action.symbol) {
                let editsPrompt = NSEvent.modifierFlags.contains(.option)
                quickActions.trigger(action, on: model.target, store: store, editsPrompt: editsPrompt, openWindow: openWindow)
            }
            .help("Start a background Claude session; Option-click to edit the prompt first")
        }
    }

    @ViewBuilder private func mergeButton(_ pr: RemotePR, offer: MergeOffer) -> some View {
        if offer.ready {
            Button("Merge…", systemImage: "arrow.triangle.merge") { store.promptMerge(pr) }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .help("Merge with the repo’s method and delete the branch (⇧⌘M)")
        } else {
            Button("Merge…", systemImage: "arrow.triangle.merge") { store.promptMerge(pr) }
                .help("\(offer.summary) (⇧⌘M)")
        }
    }

    private func mergeTint(_ offer: MergeOffer) -> Color {
        offer.ready ? Glyph(section: .readyToMerge).color : .secondary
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
        List {
            if let conversation = model.conversation.conversation {
                Section("Status") { StatusRows(conversation: conversation) }
                ChecksSection(conversation: conversation)
                ReviewersSection(model: model)
                AssigneesSection(model: model.conversation, repo: model.pullRequestRef?.repo)
                LabelsSection(model: model.conversation, repo: model.pullRequestRef?.repo)
            } else if let error = model.conversation.errorMessage {
                Text(error).font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
            if let project = store.project(for: model.target) {
                ProjectNotesSection(project: project, target: model.target)
            }
        }
    }
}

/// Failing and running checks are listed; passed and skipped ones fold into one row.
struct ChecksSection: View {
    let conversation: PRConversation
    @State private var showsPassedChecks = false

    var body: some View {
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
}

/// The labels, with add and remove when GitHub lets the viewer label.
struct LabelsSection: View {
    let model: ConversationModel
    let repo: String?
    @State private var showsPicker = DebugUI.showsLabelPicker

    var body: some View {
        if let conversation = model.conversation, let repo, !conversation.labels.isEmpty || conversation.can.label {
            Section("Labels") {
                if conversation.labels.isEmpty {
                    Text("None yet").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(conversation.labels, id: \.name) { label in
                    HStack(spacing: 6) {
                        LabelChip(label: label)
                        Spacer(minLength: 4)
                        if conversation.can.label, label.id != nil {
                            RemoveButton(help: "Remove the \(label.name) label") { toggle(label, in: conversation) }
                        }
                    }
                    .help(label.description ?? label.name)
                }
                if conversation.can.label {
                    Button("Edit Labels…", systemImage: "tag") { showsPicker = true }
                        .buttonStyle(.borderless)
                        .popover(isPresented: $showsPicker, arrowEdge: .leading) {
                            LabelPicker(repo: repo, applied: Set(conversation.labels.compactMap(\.id))) { label in
                                toggle(label, in: conversation)
                            }
                        }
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
            Section("Assignees") {
                if conversation.assignees.isEmpty {
                    if conversation.can.assign, conversation.id.isEmpty == false {
                        Button("Assign Yourself") { Task { await assignViewer(conversation, repo: repo) } }
                            .buttonStyle(.link)
                            .font(.callout)
                    } else {
                        Text("No one").font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(conversation.assignees, id: \.login) { user in
                    HStack(spacing: 6) {
                        ReviewerAvatar(url: user.avatarURL, isTeam: false, size: 18)
                        Text(user.login).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if conversation.can.assign, user.id != nil {
                            RemoveButton(help: "Unassign \(user.login)") { toggle(user, in: conversation) }
                        }
                    }
                }
                if conversation.can.assign {
                    Button("Edit Assignees…", systemImage: "person.crop.circle.badge.plus") { showsPicker = true }
                        .buttonStyle(.borderless)
                        .popover(isPresented: $showsPicker, arrowEdge: .leading) {
                            AssigneePicker(repo: repo, assigned: Set(conversation.assignees.map(\.login))) { user in
                                toggle(user, in: conversation)
                            }
                        }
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
            model.actionError = "Couldn't assign you: \(GitHubClient.describe(error))"
        }
    }
}

/// A label as GitHub draws it: its color as a tinted pill.
struct LabelChip: View {
    let label: PRLabel

    var body: some View {
        let color = Color(hex: label.color) ?? .secondary
        Text(label.name)
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.22), in: .capsule)
            .overlay(Capsule().strokeBorder(color.opacity(0.7), lineWidth: 1))
    }
}

/// The inspector rows' trailing remove control.
struct RemoveButton: View {
    let help: String
    let action: () -> Void

    var body: some View {
        Button("Remove", systemImage: "xmark.circle.fill", action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(help)
    }
}

/// The repo's labels with the applied ones checked; each click adds or removes one on GitHub.
struct LabelPicker: View {
    let repo: String
    let applied: Set<String>
    let toggle: (PRLabel) -> Void
    @State private var labels: [PRLabel] = []
    @State private var query = ""
    @State private var isLoading = true
    @State private var error: String?

    var body: some View {
        let shown = labels.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
        ChecklistPicker(
            prompt: "Filter labels", query: $query, isLoading: isLoading, isEmpty: shown.isEmpty, empty: error ?? "No labels match."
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
                labels = try await ConversationClient.labels(repo: repo)
            } catch {
                self.error = GitHubClient.describe(error)
            }
            isLoading = false
        }
    }
}

/// People who can be assigned, the viewer first; each click assigns or unassigns on GitHub.
struct AssigneePicker: View {
    let repo: String
    let assigned: Set<String>
    let toggle: (GitHubActor) -> Void
    @State private var users: [GitHubActor] = []
    @State private var query = ""
    @State private var isLoading = true

    var body: some View {
        ChecklistPicker(prompt: "Search people", query: $query, isLoading: isLoading, isEmpty: users.isEmpty, empty: "No one matches.") {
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
    }

    private func search() async {
        if !users.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
        guard !Task.isCancelled else { return }
        isLoading = true
        let found = (try? await ConversationClient.assignable(repo: repo, query: query)) ?? []
        if !Task.isCancelled {
            users = found
            isLoading = false
        }
    }
}

/// A popover list of checkable rows under a search field.
struct ChecklistPicker<Rows: View>: View {
    let prompt: String
    @Binding var query: String
    let isLoading: Bool
    let isEmpty: Bool
    let empty: String
    @ViewBuilder let rows: Rows
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(prompt, text: $query)
                    .textFieldStyle(.plain)
                    .focused($focused)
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
        }
        .frame(width: 300, height: 340)
        .onAppear { focused = true }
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
        Label {
            Text(title)
        } icon: {
            Image(systemName: symbol).foregroundStyle(color)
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
        case "MERGED": "arrow.triangle.merge"
        case "CLOSED" where conversation.isIssue: conversation.stateReason == "NOT_PLANNED" ? "nosign" : "checkmark.circle"
        case "CLOSED": "xmark.circle"
        default: conversation.isDraft ? "pencil.circle" : conversation.isIssue ? "smallcircle.filled.circle" : "arrow.triangle.pull"
        }
    }

    private var stateColor: Color {
        switch conversation.state {
        case "MERGED": .purple
        case "CLOSED" where conversation.isIssue: conversation.stateReason == "NOT_PLANNED" ? .secondary : .purple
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

extension Color {
    /// A GitHub label color, "d73a4a".
    init?(hex: String) {
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}
