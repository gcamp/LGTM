import SwiftUI

extension InboxItem {
    /// The subject's type, coloured by its state.
    var glyph: Glyph {
        let color = details.map { Self.color(of: $0.state) } ?? .secondary
        switch kind {
        case .pullRequest: return Glyph(symbol: Self.pullRequestIcon(details?.state).symbol, color: color)
        case .issue:
            // A closed issue is done, not rejected: purple as on github.com, where only closed PRs are red.
            let closed = details?.state == .closed
            return Glyph(symbol: (closed ? Octicon.issueClosed : .issueOpened).symbol, color: closed ? .purple : color)
        case .release: return Glyph(symbol: Octicon.tag.symbol, color: .secondary)
        case .discussion: return Glyph(symbol: Octicon.commentDiscussion.symbol, color: .secondary)
        case .commit: return Glyph(symbol: Octicon.gitCommit.symbol, color: .secondary)
        case .checkSuite: return Glyph(symbol: Octicon.workflow.symbol, color: .secondary)
        case .securityAlert: return Glyph(symbol: Octicon.shield.symbol, color: .orange)
        case .other: return Glyph(symbol: Octicon.bell.symbol, color: .secondary)
        }
    }

    private static func pullRequestIcon(_ state: InboxSubjectState?) -> Octicon {
        switch state {
        case .merged?: .gitMerge
        case .closed?: .gitPullRequestClosed
        case .draft?: .gitPullRequestDraft
        case .open?, nil: .gitPullRequest
        }
    }

    private static func color(of state: InboxSubjectState) -> Color {
        switch state {
        case .open: .green
        case .draft: .secondary
        case .merged: .purple
        case .closed: .red
        }
    }

    /// Read threads recede, as on github.com; one done there fades further.
    var rowOpacity: Double {
        doneOnGitHub ? 0.4 : unread ? 1 : 0.6
    }

    /// CI only matters while the PR can still change.
    var visibleCI: CIState? {
        guard let details, details.state == .open || details.state == .draft else { return nil }
        return details.ci
    }
}

extension CIState {
    var glyph: Glyph {
        switch self {
        case .passing: Glyph(symbol: "checkmark.circle.fill", color: .green)
        case .failing: Glyph(symbol: "xmark.circle.fill", color: .red)
        case .pending: Glyph(symbol: "clock.fill", color: .orange)
        }
    }

    var label: String {
        switch self {
        case .passing: "CI passing"
        case .failing: "CI failing"
        case .pending: "CI running"
        }
    }
}

extension InboxSubjectState {
    var label: String {
        switch self {
        case .open: "Open"
        case .draft: "Draft"
        case .merged: "Merged"
        case .closed: "Closed"
        }
    }
}

/// "repo#12 · Review · CI · 3h".
struct InboxCaption: View {
    let item: InboxItem

    var body: some View {
        HStack(spacing: 4) {
            // Everything else is fixed size, so only the repo name truncates.
            Text(item.shortRepo).lineLimit(1).truncationMode(.middle)
            if let number = item.number { Text(verbatim: "#\(number)").fixedSize().padding(.leading, -4) }
            Text("·")
            Text(item.shortReasonLabel).fixedSize()
            if let ci = item.visibleCI {
                Image(systemName: ci.glyph.symbol).foregroundStyle(.status(ci.glyph.color)).help(ci.label)
            }
            Spacer(minLength: 4)
            Text(item.updatedAt.shortAge)
                .fixedSize()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(help)
    }

    /// The leading glyph already shows merged, closed or draft; the tooltip spells it out with the full reason.
    private var help: String {
        [item.location, item.reasonLabel, item.details?.state.label].compactMap(\.self).joined(separator: " · ")
    }
}

/// The leading blue dot of an unread row; read rows keep its space so titles line up.
struct InboxUnreadDot: View {
    let item: InboxItem

    var body: some View {
        Circle()
            .fill(.status(.accentColor))
            .frame(width: 7, height: 7)
            .opacity(item.unread ? 1 : 0)
            .accessibilityLabel(item.unread ? "Unread" : "")
    }
}

/// The title, bold while unread or while Claude works on it, with a note under it once the thread was done on GitHub.
struct InboxRowText: View {
    let item: InboxItem
    let spacing: CGFloat
    var isClaudeActive = false

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            Text(item.title)
                .fontWeight(item.unread || isClaudeActive ? .semibold : .regular)
                .lineLimit(2)
            InboxCaption(item: item)
            if item.doneOnGitHub {
                Label("Done on GitHub", systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Open / Open in Browser / Mark as Read / Mark as Done, for context menus, the inbox detail and the Inbox menu.
/// `open` shows a thread in the main window.
struct InboxActions: View {
    enum Placement { case contextMenu, detail, mainMenu }

    /// Shared with the Review menu, which only takes it while no notification is selected.
    static let openInBrowserShortcut = KeyboardShortcut("o", modifiers: [.command, .shift])
    /// Shared with the Review menu's Mark Notification as Done, likewise.
    static let markDoneShortcut = KeyboardShortcut("d", modifiers: [.command, .shift])

    @Environment(InboxPoller.self) private var inbox
    let items: [InboxItem]
    let open: (InboxItem.ID) -> Void
    var placement = Placement.contextMenu

    var body: some View {
        if placement == .mainMenu || items.count == 1 {
            Button { if let item = items.first { open(item.id) } } label: { title("Open", icon: "macwindow") }
                .keyboardShortcut(placement == .detail ? .defaultAction : nil)
                .disabled(items.count != 1)
        }
        Button { items.forEach { inbox.openInBrowser($0) } } label: {
            title(items.count > 1 ? "Open All in Browser" : "Open in Browser", icon: "safari")
        }
        .keyboardShortcut(placement == .mainMenu && !items.isEmpty ? Self.openInBrowserShortcut : nil)
        .disabled(items.isEmpty)
        Button { inbox.markRead(items) } label: { title("Mark as Read", icon: "envelope.open") }
            .keyboardShortcut(placement == .mainMenu ? KeyboardShortcut("u", modifiers: [.command, .shift]) : nil)
            .disabled(!items.contains(where: \.unread))
        Button { inbox.markDone(items) } label: { title("Mark as Done", icon: "checkmark") }
            .keyboardShortcut(placement == .mainMenu && !items.isEmpty ? Self.markDoneShortcut : nil)
            .disabled(items.isEmpty)
    }

    /// Only context menus show icons.
    @ViewBuilder
    private func title(_ text: String, icon: String) -> some View {
        if placement == .contextMenu {
            Label(text, systemImage: icon)
        } else {
            Text(text)
        }
    }
}

extension View {
    /// A hover-only control keeps its place in the layout, so revealing it never reflows the row.
    func revealed(_ shown: Bool) -> some View {
        let visible = shown || DebugUI.forcesHover
        return opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible)
    }
}

/// The hover button that marks a row done.
struct InboxDoneButton: View {
    @Environment(InboxPoller.self) private var inbox
    let item: InboxItem

    var body: some View {
        Button("Mark as done", systemImage: "checkmark") { inbox.markDone([item]) }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Mark as done")
    }
}

/// The popover's unread threads, ending with "Mark all as done", confirmed inline since the popover can't host a dialog.
/// Read ones stay in the main window only, so they don't push the PRs out of the popover.
struct InboxMenuSection: View {
    @Environment(AppStore.self) private var store
    @Environment(InboxPoller.self) private var inbox
    let open: (InboxItem.ID) -> Void
    @State private var confirmingAllDone = false

    var body: some View {
        let items = store.unreadInbox
        if !items.isEmpty || inbox.lastError != nil {
            Text("Inbox  \(items.count)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.top, 4)
            if let error = inbox.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
            }
            ForEach(items) { item in
                InboxMenuRow(item: item, open: open)
            }
            if !items.isEmpty {
                markAllDone(items)
                    .controlSize(.large)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
            }
        }
    }

    @ViewBuilder private func markAllDone(_ items: [InboxItem]) -> some View {
        if confirmingAllDone {
            HStack {
                Button {
                    inbox.markDone(items)
                    confirmingAllDone = false
                } label: {
                    Text("Mark \(items.count) as done on GitHub").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                Button("Cancel") { confirmingAllDone = false }
                    .buttonStyle(.bordered)
            }
        } else {
            Button {
                confirmingAllDone = true
            } label: {
                Text("Mark all \(items.count) as done").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }
}

private struct InboxMenuRow: View {
    let item: InboxItem
    let open: (InboxItem.ID) -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            InboxUnreadDot(item: item)
            GlyphImage(item.glyph.symbol)
                .foregroundStyle(item.glyph.color)
                .frame(width: 16)
            InboxRowText(item: item, spacing: 2)
            InboxDoneButton(item: item).revealed(isHovered)
        }
        .opacity(item.rowOpacity)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .background(isHovered ? Color.primary.opacity(0.08) : .clear, in: .rect(cornerRadius: 6))
        .onHover { isHovered = $0 }
        .onTapGesture { open(item.id) }
        .contextMenu { InboxActions(items: [item], open: open) }
    }
}

/// A notification in the main window's sidebar. A click opens it in the window; keyboard selection waits for Return.
struct InboxSidebarRow: View {
    @Environment(ReviewHub.self) private var hub
    let item: InboxItem
    /// Passed in: the row's `backgroundProminence` goes stale when the selection changes.
    var isSelected = false
    @State private var isHovered = false

    var body: some View {
        let isClaudeActive = hub.isClaudeActive(on: item)
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            InboxUnreadDot(item: item)
            GlyphImage(item.glyph.symbol)
                .foregroundStyle(.status(item.glyph.color))
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                InboxRowText(item: item, spacing: 3, isClaudeActive: isClaudeActive)
                if let target = InboxSubject(item).reviewTarget { ClaudeStatusLabel(target: target) }
            }
            InboxDoneButton(item: item).revealed(isHovered)
        }
        // The dot sits in the projects' chevron column, so the glyph and title line up with a project's folder and name.
        .padding(.leading, -13)
        .padding(.vertical, 3)
        // Faded white on the accent highlight looks washed out, so a selected row keeps full strength.
        .opacity(isClaudeActive || isSelected ? 1 : item.rowOpacity)
        .onHover { isHovered = $0 }
        .simultaneousGesture(TapGesture().onEnded(openUnlessExtendingSelection))
    }

    private func openUnlessExtendingSelection() {
        guard NSEvent.modifierFlags.isDisjoint(with: [.command, .shift]) else { return }
        hub.openInbox(item.id)
    }
}

/// The main window's detail when notifications are selected but none is open.
struct InboxDetail: View {
    @Environment(ReviewHub.self) private var hub
    let items: [InboxItem]

    var body: some View {
        if items.count == 1, let item = items.first {
            ContentUnavailableView {
                Label { Text(item.title) } icon: { GlyphImage(item.glyph.symbol) }
            } description: {
                Text(summary(of: item))
            } actions: {
                actions
            }
        } else if items.isEmpty {
            ContentUnavailableView("Not in the inbox anymore", systemImage: "tray")
        } else {
            ContentUnavailableView {
                Label("\(items.count) notifications selected", systemImage: "tray.full")
            } actions: {
                actions
            }
        }
    }

    private var actions: some View {
        HStack {
            InboxActions(items: items, open: hub.openInbox, placement: .detail)
        }
    }

    private func summary(of item: InboxItem) -> String {
        var parts = ["\(item.repo)\(item.number.map { "#\($0)" } ?? "")", item.reasonLabel]
        if item.doneOnGitHub { parts.append("Done on GitHub") }
        if let author = item.details?.author { parts.append("by \(author)") }
        if let state = item.details?.state { parts.append(state.label) }
        if let ci = item.visibleCI { parts.append(ci.label) }
        return parts.joined(separator: " · ")
    }
}
