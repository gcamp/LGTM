import AppKit
import SwiftUI

/// Threads marked done, PRs merged or closed and trials gone in the last two weeks, by day; a PR opens in the main window.
struct HistoryWindow: View {
    static let id = "history"

    @Environment(AppStore.self) private var store
    @Environment(ReviewHub.self) private var hub
    @Environment(InboxPoller.self) private var inbox
    @State private var query = ""
    @State private var selection: Set<HistoryEntry.ID> = []

    var body: some View {
        let entries = store.history.entries.filter(matches)
        List(selection: $selection) {
            ForEach(HistoryDay.group(entries, now: .now)) { day in
                Section(day.title) {
                    ForEach(day.entries) { entry in
                        HistoryRow(entry: entry).tag(entry.id)
                    }
                }
            }
        }
        .contextMenu(forSelectionType: HistoryEntry.ID.self) { ids in
            menu(for: store.history.entries(ids))
        } primaryAction: { ids in
            store.history.entries(ids).forEach(open)
        }
        .onDeleteCommand { store.history.remove(selection) }
        .searchable(text: $query, placement: .toolbar, prompt: "Search History")
        .overlay {
            if entries.isEmpty {
                if query.isEmpty {
                    ContentUnavailableView(
                        "No History", systemImage: "clock",
                        description: Text("Notifications you mark as done, and PRs and trials that leave the sidebar, stay here for two weeks."))
                } else {
                    ContentUnavailableView.search(text: query)
                }
            }
        }
        .navigationTitle("History")
        .frame(minWidth: 420, minHeight: 320)
        .onAppear { store.history.reload() }
    }

    private func matches(_ entry: HistoryEntry) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        let text = [entry.title, entry.repo ?? "", entry.number.map { "#\($0)" } ?? "", entry.branch ?? ""].joined(separator: " ")
        return words.allSatisfy { text.localizedCaseInsensitiveContains($0) }
    }

    @ViewBuilder private func menu(for entries: [HistoryEntry]) -> some View {
        if entries.count == 1, let entry = entries.first, entry.reviewTarget != nil {
            Button("Open in \(AppName.display)", systemImage: "macwindow") { open(entry) }
        }
        let links = entries.compactMap(\.url)
        Button("Open in Browser", systemImage: "safari") { links.forEach { NSWorkspace.shared.open($0) } }
            .disabled(links.isEmpty)
        let restorable = entries.compactMap(\.threadId).filter(inbox.canRestore)
        if !restorable.isEmpty {
            Button("Move Back to Inbox", systemImage: "tray.and.arrow.down") {
                inbox.restore(restorable)
                store.history.remove(Set(entries.filter { $0.threadId.map(restorable.contains) ?? false }.map(\.id)))
            }
        }
        let worktrees = entries.compactMap(\.existingWorktree)
        if !worktrees.isEmpty {
            Button("Show Worktree in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting(worktrees) }
        }
        Divider()
        Button("Copy Link", systemImage: "link") { Pasteboard.copy(links.map(\.absoluteString).joined(separator: "\n")) }
            .disabled(links.isEmpty)
        let branches = entries.compactMap(\.branch)
        if !branches.isEmpty {
            Button(branches.count > 1 ? "Copy Branch Names" : "Copy Branch Name", systemImage: "arrow.triangle.branch") {
                Pasteboard.copy(branches.joined(separator: "\n"))
            }
        }
        Divider()
        Button("Remove from History", systemImage: "trash") { store.history.remove(Set(entries.map(\.id))) }
    }

    /// A PR opens as a review in the main window; anything else on GitHub opens in the browser.
    private func open(_ entry: HistoryEntry) {
        if let target = entry.reviewTarget {
            hub.navigation.visit(target)
            MainWindowOpener.open()
        } else if let url = entry.url {
            NSWorkspace.shared.open(url)
        } else if let worktree = entry.existingWorktree {
            NSWorkspace.shared.activateFileViewerSelecting([worktree])
        }
    }
}

/// An entry's kind, title and where it lives, with when it was done.
struct HistoryRow: View {
    let entry: HistoryEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            GlyphImage(entry.glyph.symbol)
                .foregroundStyle(.status(entry.glyph.color))
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .lineLimit(1)
                    .help(entry.title)
                HStack(spacing: 6) {
                    Text(entry.location).lineLimit(1)
                    Spacer(minLength: 8)
                    Text("Done \(entry.doneAt.formatted(date: .omitted, time: .shortened))")
                        .monospacedDigit()
                        .fixedSize()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
