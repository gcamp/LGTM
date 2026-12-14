import SwiftUI

/// A sidebar section's header: a quiet full-width toggle, a chevron shown on hover or while collapsed, its count or badge.
struct SidebarSectionHeader: View {
    let title: String
    @Binding var isExpanded: Bool
    var count = 0
    /// Shown instead of the count, in an accent capsule, when above zero.
    var badge = 0
    var badgeHelp = ""
    @State private var isHovered = false
    /// Puts the title in the projects' disclosure chevron column.
    private static let leadingShift: CGFloat = 20

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { isExpanded.toggle() }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 12)
                    .opacity(isHovered || !isExpanded ? 1 : 0)
                Spacer(minLength: 4)
                if badge > 0 {
                    Text("\(badge)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 1)
                        .background(Color.accentColor, in: .capsule)
                        .help(badgeHelp)
                } else if count > 0 {
                    Text("\(count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(.primary.opacity(isHovered ? 0.07 : 0), in: .rect(cornerRadius: 6))
            .contentShape(.rect)
            // Keeps the count in the column of the projects' counts.
            .padding(.leading, -Self.leadingShift)
            .padding(.trailing, -6)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(isExpanded ? "Collapse \(title)" : "Expand \(title)")
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
        .accessibilityAddTraits(.isHeader)
        .padding(.top, 10)
    }
}

/// A project's row: name, whether it has notes, how many items the user can act on and whether any needs them.
struct ProjectHeader: View {
    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    @Environment(ProjectStore.self) private var projects
    let group: ProjectGroup
    let tail: SidebarTail
    var isSelected = false

    var body: some View {
        let hasNotes = projects.projectsWithNotes.contains(group.id)
        HStack(spacing: 6) {
            Image(systemName: group.project.archived ? "archivebox" : "folder")
                .foregroundStyle(folderStyle)
                .frame(width: 18)
            Text(group.project.name)
                .fontWeight(.medium)
                .lineLimit(1)
            if hasNotes {
                Image(systemName: "note.text")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if group.items.contains(where: { store.rowNotifications($0.target).contains(where: \.unread) }) {
                Image(systemName: "bell.fill")
                    .font(.caption2)
                    .foregroundStyle(.tint)
                    .help("Unread GitHub notifications")
            }
            if hub.needsAttention(tail.actionable.filter { !store.isSnoozed($0.target) }) {
                Circle().fill(.orange).frame(width: 7, height: 7)
                    .help("Something here needs you")
            }
            if !tail.actionable.isEmpty {
                Text("\(tail.actionable.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help(tail.waiting.isEmpty ? "" : "\(tail.waiting.count) more waiting on others")
            }
        }
        .help(hasNotes ? "Click to see notes" : "")
    }

    /// Accent-tinted, except archived or selected, where it would vanish into the accent highlight.
    private var folderStyle: AnyShapeStyle {
        group.project.archived || isSelected ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint)
    }
}

/// The full-width row that shows or hides a group's items waiting on others; quieter than "Mark all as done".
struct WaitingTailToggle: View {
    let count: Int
    let expanded: Bool
    let toggle: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 14)
                Text("\(expanded ? "Hide" : "Show") \(count) waiting on others")
                Spacer(minLength: 0)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .contentShape(.rect)
            .background(.primary.opacity(isHovered ? 0.09 : 0.045), in: .rect(cornerRadius: 6))
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(expanded ? "Hide items waiting on a reviewer or Claude, or snoozed" : "Show items waiting on a reviewer or Claude, or snoozed")
    }
}

/// A session's loose items offered as a project, with a name the user can change before accepting.
struct SuggestionRow: View {
    @Environment(ProjectStore.self) private var projects
    @Environment(ReviewHub.self) private var hub
    let suggestion: ProjectSuggestion
    let titles: [String]
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField("Project name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(accept)
            Text("\(suggestion.members.count) items from one Claude session")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(titles.joined(separator: "\n"))
            HStack {
                Button("Create Project", action: accept)
                Button("Dismiss") { projects.dismiss(suggestion) }
            }
            .controlSize(.small)
        }
        .padding(.vertical, 3)
        .onAppear { if name.isEmpty { name = suggestion.name } }
    }

    private func accept() {
        guard let id = projects.accept(suggestion, name: name) else { return }
        hub.selectedProject = id
    }
}

/// A trial or PR: title, where it lives, and where its review stands.
struct ItemRow: View {
    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    @Environment(QuickActionRunner.self) private var quickActions
    let item: ProjectItem
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            let glyph = snooze == nil ? Glyph(item: item) : .snoozed
            Image(systemName: glyph.symbol)
                .foregroundStyle(glyph.color)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    Text(location)
                    Text("·")
                    Text(branch).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(item.date.shortAge)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let run = quickActions.activeRun(for: item.target) { RunningLabel(run: run) }
                HStack(spacing: 8) {
                    if let snooze {
                        SnoozeStatusLabel(
                            record: snooze, hasActivity: store.hasActivityWhileSnoozed(item.target), detail: sectionTitle)
                    } else {
                        statusLabel
                    }
                    if store.isBackFromSnooze(item.target) { BackFromSnoozeLabel() }
                    RowNotificationLabel(target: item.target)
                    let model = hub.model(for: item.target)
                    if let phase = model.deliveryPhase { DeliveryLabel(phase: phase) }
                    let pending = model.pendingCount
                    if pending > 0 {
                        Label(pending == 1 ? "1 pending" : "\(pending) pending", systemImage: "text.bubble")
                            .foregroundStyle(.orange)
                            .help("Comments and replies not sent to Claude yet")
                    }
                }
                .font(.caption)
            }
            if let pr = store.handleablePR(item.target) {
                let action = HandledAction(prs: [pr])
                Button(action.title, systemImage: action.symbol) { store.toggleHandled([pr]) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(action.title)
                    .revealed(isHovered)
            }
            SnoozeHoverButton(target: item.target, isHovered: isHovered)
        }
        .padding(.vertical, 3)
        .opacity(isHandled ? 0.6 : snooze != nil ? 0.7 : 1)
        .onHover { isHovered = $0 }
    }

    private var location: String {
        switch item {
        case .trial(let trial): URL(fileURLWithPath: trial.repoPath).lastPathComponent
        case .pullRequest(let pr): "\(pr.shortRepo)#\(pr.number)"
        }
    }

    private var branch: String {
        switch item {
        case .trial(let trial): trial.branch
        case .pullRequest(let pr): pr.headRef
        }
    }

    private var snooze: SnoozeRecord? { store.snooze(for: item.target) }

    private var sectionTitle: String? {
        if case .pullRequest(let pr) = item, pr.section != .draft { return pr.section.title }
        return nil
    }

    private var isHandled: Bool {
        if case .pullRequest(let pr) = item { return pr.handled }
        return false
    }

    @ViewBuilder private var statusLabel: some View {
        if case .pullRequest(let pr) = item, pr.section != .draft {
            HStack(spacing: 4) {
                Text(pr.handled ? "\(pr.section.title), handled" : pr.section.title)
                    .foregroundStyle(pr.needsAttention ? Glyph(section: pr.section).color : .secondary)
                if pr.hasConflicts {
                    GlyphImage(Octicon.gitMerge.symbol).foregroundStyle(.orange).help("Merge conflicts")
                }
            }
        } else {
            switch hub.status(for: item.target) {
            case .unreviewed:
                Label("Not reviewed", systemImage: "circle.dashed").foregroundStyle(.secondary)
            case .waiting:
                Label("Waiting on Claude", systemImage: "hourglass").foregroundStyle(.blue)
            case .newCommits:
                Label("New commits", systemImage: "arrow.triangle.branch").foregroundStyle(.green)
            }
        }
    }
}

/// A quick action still running on the item, e.g. "Fixing CI…".
struct RunningLabel: View {
    let run: QuickActionRun

    var body: some View {
        HStack(spacing: 5) {
            if run.phase == .blocked {
                Image(systemName: "exclamationmark.bubble.fill")
            } else {
                ProgressView().controlSize(.mini)
            }
            Text(run.phase == .blocked ? "\(run.action.title) needs input" : run.action.runningLabel)
        }
        .font(.caption)
        .foregroundStyle(run.phase == .blocked ? .orange : .blue)
    }
}

/// The sidebar's short form of the review's delivery banner.
struct DeliveryLabel: View {
    let phase: DeliveryPhase

    var body: some View {
        switch phase {
        case .sending:
            Label("Sending…", systemImage: "paperplane").foregroundStyle(.blue)
        case .live:
            Label("Sent", systemImage: "paperplane.fill").foregroundStyle(.blue)
        case .background(let state):
            switch state {
            case nil, .working?: Label("Claude working", systemImage: "gearshape.2").foregroundStyle(.blue)
            case .blocked?: Label("Needs input", systemImage: "exclamationmark.bubble").foregroundStyle(.orange)
            case .idle?: Label("Claude done", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            case .gone?: Label("Session ended", systemImage: "stop.circle").foregroundStyle(.secondary)
            }
        case .replied:
            Label("Claude replied", systemImage: "text.bubble.fill").foregroundStyle(.green)
        case .failed:
            Label("Not delivered", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        }
    }
}
