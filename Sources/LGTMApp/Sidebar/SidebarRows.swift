import SwiftUI

/// A row's content at its place under projects and groups, after a chevron when it folds. The chevron stays in the column
/// the headers and inbox dots share.
struct SidebarIndented<Content: View>: View {
    let row: SidebarRow
    let setExpanded: (Bool) -> Void
    @ViewBuilder let content: Content
    private static var chevronWidth: CGFloat { 13 }

    var body: some View {
        let chevronIndent = CGFloat(row.level) * 12
        content
            .padding(.leading, chevronIndent + (row.isInProject ? 10 : 0))
            .overlay(alignment: .leading) {
                if row.isFolder {
                    Button { setExpanded(row.isExpanded == false) } label: {
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(row.isExpanded == false ? 0 : 90))
                            .animation(.snappy(duration: 0.2), value: row.isExpanded)
                            .frame(width: Self.chevronWidth)
                            .frame(maxHeight: .infinity)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(row.isExpanded == nil)
                    .accessibilityLabel(row.isExpanded == false ? "Expand" : "Collapse")
                    .offset(x: chevronIndent - Self.chevronWidth)
                }
            }
    }
}

/// Blurs the rows that scroll under the filter bar, as SwiftUI's own scroll views do under a `safeAreaBar`.
struct SidebarBottomFade: View {
    var body: some View {
        Rectangle()
            .fill(.ultraThinMaterial)
            .mask { LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .center) }
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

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
            isExpanded.toggle()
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
                    .animation(.snappy(duration: 0.2), value: isExpanded)
                    .frame(width: 12)
                    .opacity(isHovered || !isExpanded ? 1 : 0)
                Spacer(minLength: 4)
                if badge > 0 {
                    SidebarCountBadge(count: badge, unread: true).help(badgeHelp)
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

/// A project's row: name, whether it has notes, and one badge for how many items the user can act on.
struct ProjectHeader: View {
    @Environment(AppStore.self) private var store
    @Environment(ProjectStore.self) private var projects
    let group: ProjectGroup
    let tail: SidebarTail
    var isSelected = false

    var body: some View {
        let hasNotes = projects.projectsWithNotes.contains(group.id)
        let unread = group.items.contains { store.rowNotifications($0.target).contains(where: \.unread) }
        let ready = tail.actionable.contains(where: Self.isReadyToMerge)
        let snooze = store.snooze(for: .project(group.id))
        HStack(spacing: 6) {
            Image(systemName: group.project.archived ? "archivebox" : snooze != nil ? "moon.zzz" : "folder")
                .foregroundStyle(folderStyle)
                .frame(width: 18)
            Text(group.project.name)
                .fontWeight(.medium)
                .lineLimit(1)
            if hasNotes {
                Image(systemName: "note.text")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 4)
            if let snooze {
                Text(SnoozeFormat.wakeLabel(snooze, now: .now))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(snooze.note ?? "")
            } else if unread || !tail.actionable.isEmpty {
                SidebarCountBadge(count: tail.actionable.count, unread: unread, ready: ready)
                    .help(badgeHelp(unread: unread, ready: ready))
            } else if group.isDone {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(Color.statusGreen))
                    .frame(minWidth: 22)
                    .help("Nothing left in this project")
                    .accessibilityLabel("Nothing left")
            }
        }
        .help(hasNotes ? "Click to see notes" : "")
        .opacity(snooze != nil && !isSelected ? 0.7 : 1)
    }

    private static func isReadyToMerge(_ item: ProjectItem) -> Bool {
        if case .pullRequest(let pr) = item { pr.section == .readyToMerge && !pr.handled } else { false }
    }

    private func badgeHelp(unread: Bool, ready: Bool) -> String {
        var parts = ["\(tail.actionable.count) for you"]
        if ready { parts.append("ready to merge") }
        let waiting = tail.top.count - tail.actionable.count + tail.waiting.count
        if waiting > 0 { parts.append("\(waiting) waiting on others") }
        if unread { parts.append("unread GitHub notifications") }
        return parts.joined(separator: ", ")
    }

    /// Accent-tinted, except archived or selected, where it would vanish into the accent highlight.
    private var folderStyle: AnyShapeStyle {
        group.project.archived || isSelected ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint)
    }
}

/// A sidebar count in a capsule: quiet gray, accent-filled with a bell while it carries unread notifications, or
/// green with a checkmark while a PR is ready to merge. On a selected row it turns white so it stays visible.
struct SidebarCountBadge: View {
    let count: Int
    var unread = false
    var ready = false
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        HStack(spacing: 2) {
            if unread {
                Image(systemName: "bell.fill").imageScale(.small)
            } else if ready {
                Image(systemName: "checkmark").imageScale(.small)
            }
            if count > 0 || !unread { Text("\(count)").contentTransition(.numericText(value: Double(count))) }
        }
        .animation(.snappy, value: count)
        .font(.caption.weight(highlighted ? .semibold : .medium).monospacedDigit())
        .foregroundStyle(foreground)
        .padding(.horizontal, 6)
        .frame(minWidth: 22, minHeight: 17)
        .background(fill, in: .capsule)
        .fixedSize()
    }

    private var isOnAccent: Bool { prominence == .increased }
    private var highlighted: Bool { unread || ready }
    /// Unread wins over ready to merge: it's the more urgent of the two.
    private var tint: Color { unread ? .accentColor : .statusGreen }

    private var foreground: Color {
        switch (highlighted, isOnAccent) {
        case (true, true): tint
        case (true, false), (false, true): .white
        case (false, false): .secondary
        }
    }

    private var fill: Color {
        switch (highlighted, isOnAccent) {
        case (true, true): .white
        case (true, false): tint
        case (false, true): .white.opacity(0.22)
        case (false, false): .primary.opacity(0.08)
        }
    }
}

/// The full-width row that shows or hides what is folded: a group's items waiting on others, or the snoozed projects.
/// Quieter than "Mark all as done".
struct SidebarFoldToggle: View {
    let title: String
    let help: String
    let expanded: Bool
    let toggle: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 14)
                Text(title)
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
        .help(help)
    }
}

/// The inbox's last row, styled like the waiting toggle: shows or hides read threads, and marks every thread done.
struct InboxFooter: View {
    let readCount: Int
    let total: Int
    @Binding var showsRead: Bool
    let markAllDone: () -> Void
    @State private var hovered: Part?

    private enum Part { case toggle, markAll }

    var body: some View {
        HStack(spacing: 0) {
            if readCount > 0 {
                button(.toggle, help: showsRead ? "Hide threads you've read" : "Show threads you've read") {
                    showsRead.toggle()
                } label: {
                    Image(systemName: showsRead ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 14)
                    Text("\(showsRead ? "Hide" : "Show") \(readCount) read")
                }
            }
            Spacer(minLength: 4)
            button(.markAll, help: "Mark all \(total) notifications as done") {
                markAllDone()
            } label: {
                Image(systemName: "checkmark")
                    .font(.caption2.weight(.semibold))
                Text("Mark All Done")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .background(.primary.opacity(0.045), in: .rect(cornerRadius: 6))
        .padding(.vertical, 2)
    }

    private func button(
        _ part: Part, help: String, action: @escaping () -> Void, @ViewBuilder label: () -> some View
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) { label() }
                .padding(.vertical, 5)
                .padding(.horizontal, 6)
                .contentShape(.rect)
                .background(.primary.opacity(hovered == part ? 0.05 : 0), in: .rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? part : (hovered == part ? nil : hovered) }
        .help(help)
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
        hub.navigation.selectedProject = id
    }
}

/// A trial or PR: title, where it lives, and where its review stands.
struct ItemRow: View {
    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    @Environment(QuickActionRunner.self) private var quickActions
    let item: ProjectItem
    /// Passed in: the row's `backgroundProminence` goes stale when the selection changes.
    var isSelected = false
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            let glyph = store.isSnoozed(item.target) ? .snoozed : Glyph(item: item)
            Image(systemName: glyph.symbol)
                .foregroundStyle(.status(glyph.color))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .lineLimit(2)
                // A PR is known by its repo and number, a trial by its branch; the other shows on hover.
                HStack(spacing: 4) {
                    switch item {
                    case .trial(let trial):
                        Text(URL(fileURLWithPath: trial.repoPath).lastPathComponent).lineLimit(1)
                        Text("·")
                        Text(trial.branch).lineLimit(1).truncationMode(.middle).layoutPriority(-1)
                        if let slot { StackSlotLabel(slot: slot) }
                    case .pullRequest(let pr):
                        Text(pr.shortRepo).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: "#\(pr.number)").fixedSize().padding(.leading, -4)
                        if let slot { StackSlotLabel(slot: slot) }
                    }
                    Spacer(minLength: 4)
                    Text(item.date.shortAge).lineLimit(1).fixedSize()
                }
                .help(item.branch)
                .font(.caption)
                .foregroundStyle(.secondary)
                // Always this one line: a row that grew with its own status would push the others around.
                HStack(spacing: 8) {
                    if let priority = item.priority { PriorityLabel(priority: priority) }
                    if let run = quickActions.activeRun(for: item.target) {
                        RunningLabel(run: run)
                    } else if let snooze {
                        SnoozeStatusLabel(
                            record: snooze, hasActivity: store.hasActivityWhileSnoozed(item.target), detail: sectionTitle)
                    } else {
                        statusLabel
                    }
                    if store.isBackFromSnooze(item.target) { BackFromSnoozeLabel() }
                    RowNotificationLabel(target: item.target)
                    let model = hub.model(for: item.target)
                    UnreadReplyLabel(count: model.unreadReplyCount)
                    if let phase = model.deliveryPhase { DeliveryLabel(phase: phase) }
                    if model.pendingCount > 0 {
                        Label(model.pendingLabel, systemImage: "text.bubble")
                            .foregroundStyle(.status(.orange))
                            .help("Comments and replies not sent to Claude yet")
                    }
                }
                .font(.caption)
                .lineLimit(1)
            }
            if let pr = store.handleablePR(item.target) {
                let action = HandledAction(prs: [pr])
                Button(action.title, systemImage: action.symbol) { store.toggleHandled([pr]) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(action.title)
                    .revealed(isHovered)
            } else if let pr = store.markablePR(item.target) {
                let action = MyTurnAction(prs: [pr])
                Button(action.title, systemImage: action.symbol) { store.toggleMyTurn([pr]) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(action.title)
                    .revealed(isHovered)
            }
            SnoozeHoverButton(target: item.target, isHovered: isHovered)
        }
        .padding(.vertical, 3)
        // Faded white on the accent highlight looks washed out, so a selected row keeps full strength.
        .opacity(isSelected ? 1 : isHandled ? 0.6 : snooze != nil ? 0.7 : 1)
        .onHover { isHovered = $0 }
    }

    private var snooze: SnoozeRecord? { store.snooze(for: item.target) }
    private var slot: StackSlot? { store.stacks.slot(of: item) }

    private var sectionTitle: String? {
        if case .pullRequest(let pr) = item, pr.section != .draft { return pr.statusTitle }
        return nil
    }

    private var isHandled: Bool {
        if case .pullRequest(let pr) = item { return pr.handled }
        return false
    }

    @ViewBuilder private var statusLabel: some View {
        if case .pullRequest(let pr) = item, pr.section != .draft {
            HStack(spacing: 4) {
                Text(pr.myTurn ? "My turn" : pr.handled ? "\(pr.section.title), handled" : pr.statusTitle)
                    .foregroundStyle(.status(pr.needsAttention ? Glyph(item: item).color : .secondary))
                if pr.hasConflicts {
                    GlyphImage(Octicon.gitMerge.symbol).foregroundStyle(.status(.orange)).help("Merge conflicts")
                }
                if pr.needsReviewer { NoReviewerIcon() }
            }
        } else {
            // No icon, so the status lines up with the title like a PR's does.
            switch hub.status(for: item.target) {
            case .unreviewed: Text("Not reviewed").foregroundStyle(.secondary)
            case .waiting: Text("Waiting on Claude").foregroundStyle(.status(.blue))
            case .replied: Text("Claude replied").foregroundStyle(.status(.statusGreen))
            case .newCommits: Text("New commits").foregroundStyle(.status(.statusGreen))
            }
        }
    }
}

/// Warns that an open PR has no reviewer, so nobody will review it.
struct NoReviewerIcon: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.status(.orange))
            .help(Self.explanation)
    }

    static let explanation = "No reviewer requested: nobody will review this PR"
}

/// Where a review sits in its stack, as GitHub's pill shows it: "2/3".
struct StackSlotLabel: View {
    let slot: StackSlot

    var body: some View {
        HStack(spacing: 2) {
            GlyphImage(Octicon.stack.symbol).imageScale(.small)
            Text(slot.label).monospacedDigit()
        }
        .fixedSize()
        .help(slot.number.map { "PR \(slot.position) of \(slot.size) in stack #\(String($0))" }
            ?? "\(slot.position) of \(slot.size) in its stack, trials included")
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
        .foregroundStyle(.status(run.phase == .blocked ? .orange : .blue))
    }
}

/// What Claude is doing for a PR, from a quick action or the last review sent: for rows that show nothing else of the review.
struct ClaudeStatusLabel: View {
    @Environment(ReviewHub.self) private var hub
    @Environment(QuickActionRunner.self) private var quickActions
    let target: ReviewTarget

    var body: some View {
        let model = hub.model(for: target)
        UnreadReplyLabel(count: model.unreadReplyCount).font(.caption)
        if let run = quickActions.activeRun(for: target) {
            RunningLabel(run: run)
        } else if let phase = model.deliveryPhase {
            DeliveryLabel(phase: phase).font(.caption)
        }
    }
}

private struct UnreadReplyLabel: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Label(count == 1 ? "1 new reply" : "\(count) new replies", systemImage: "text.bubble.fill")
                .foregroundStyle(.status(.statusGreen))
                .help("Unread replies from Claude")
        }
    }
}

/// The sidebar's short form of the review's delivery banner.
struct DeliveryLabel: View {
    let phase: DeliveryPhase

    var body: some View {
        switch phase {
        case .sending:
            Label("Sending…", systemImage: "paperplane").foregroundStyle(.status(.blue))
        case .live:
            Label("Sent", systemImage: "paperplane.fill").foregroundStyle(.status(.blue))
        case .background(let state):
            switch state {
            case nil, .working?: Label("Claude working", systemImage: "gearshape.2").foregroundStyle(.status(.blue))
            case .blocked?: Label("Needs input", systemImage: "exclamationmark.bubble").foregroundStyle(.status(.orange))
            case .idle?: Label("Claude done", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            case .gone?: Label("Session ended", systemImage: "stop.circle").foregroundStyle(.secondary)
            }
        case .failed:
            Label("Not delivered", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.status(.red))
        }
    }
}

/// Takes the Inbox's place once every notification is done, with a bounce when it shows.
struct InboxZeroRow: View {
    @State private var bounces = 0

    var body: some View {
        Label {
            Text("Inbox zero").foregroundStyle(.secondary)
        } icon: {
            Image(systemName: "checkmark.seal.fill")
                .foregroundStyle(.statusGreen)
                .symbolEffect(.bounce, options: .nonRepeating, value: bounces)
        }
        .font(.callout)
        .padding(.vertical, 2)
        .selectionDisabled()
        .task {
            try? await Task.sleep(for: .milliseconds(250))
            bounces += 1
        }
    }
}
