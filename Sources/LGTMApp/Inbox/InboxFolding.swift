import SwiftUI

/// Inbox threads split between the Inbox and the sidebar rows of the PRs they are about, which show them instead.
struct InboxFolding: Equatable {
    /// The Inbox section: threads with no row of their own.
    var unfolded: [InboxItem] = []
    /// Threads a row shows, newest first.
    var byRow: [ReviewTarget: [InboxItem]] = [:]

    init() {}

    init(inbox: [InboxItem], sidebar: SidebarGrouping) {
        let rows = Self.rows(of: sidebar)
        for item in inbox {
            if let target = item.pullRequestRef.flatMap({ rows[$0] }) {
                byRow[target, default: []].append(item)
            } else {
                unfolded.append(item)
            }
        }
    }

    /// Rows with an unread thread, which the status filter and the waiting tail never hide.
    var unreadRows: Set<ReviewTarget> {
        Set(byRow.filter { $0.value.contains(where: \.unread) }.keys)
    }

    func row(of id: InboxItem.ID) -> ReviewTarget? {
        byRow.first { $0.value.contains { $0.id == id } }?.key
    }

    /// Every row by its PR; a trial stands for the draft PR it mirrors.
    private static func rows(of sidebar: SidebarGrouping) -> [PullRequestRef: ReviewTarget] {
        var rows: [PullRequestRef: ReviewTarget] = [:]
        for item in sidebar.groups.flatMap(\.items) + sidebar.loose {
            switch item {
            case .trial(let trial): if let ref = trial.draftPullRequest { rows[ref] = item.target }
            case .pullRequest(let pr): rows[pr.ref] = item.target
            }
        }
        return rows
    }
}

extension InboxItem {
    /// The PR a PR thread is about, which the sidebar's rows go by.
    var pullRequestRef: PullRequestRef? {
        guard kind == .pullRequest, let number else { return nil }
        return PullRequestRef(repo: repo, number: number)
    }

    /// What happened, for a row of the user's own PR, where "Author" says nothing.
    var activityLabel: String { reason == "author" ? "New activity" : reasonLabel }
}

/// The unread GitHub notifications about a PR, on its row in the sidebar or the menu bar.
struct RowNotificationLabel: View {
    @Environment(AppStore.self) private var store
    let target: ReviewTarget

    var body: some View {
        let unread = store.rowNotifications(target).filter(\.unread)
        if let newest = unread.first {
            Label(unread.count == 1 ? newest.activityLabel : "\(newest.activityLabel) +\(unread.count - 1)", systemImage: "bell.fill")
                .foregroundStyle(.status(.accentColor))
                .help(unread.map(\.activityLabel).joined(separator: ", "))
        }
    }
}
