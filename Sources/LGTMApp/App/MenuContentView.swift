import SwiftUI

/// The menu bar popover: GitHub notifications, things to review locally, then the user's open PRs grouped by status.
struct MenuContentView: View {
    @Environment(AppStore.self) private var store
    @Environment(PRPoller.self) private var poller
    @Environment(InboxPoller.self) private var inbox
    @Environment(ReviewHub.self) private var hub
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @AppStorage(Preferences.showsInboxKey) private var showsInbox = Preferences.defaultShowsInbox

    private static let githubSections: [PRSection] = [.ciFailing, .changesRequested, .readyToMerge, .awaitingReview]

    var body: some View {
        VStack(spacing: 0) {
            StatusErrors()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if showsInbox { InboxMenuSection(open: openNotification) }
                    toReviewSection
                    myTurnSection
                    ForEach(Self.githubSections, id: \.self) { section in
                        githubSection(section)
                    }
                    if isEmpty {
                        Text(poller.lastRefreshed == nil ? "Loading…" : "Nothing open")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 20)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 560)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            footer
        }
        .frame(width: 380)
    }

    private var isEmpty: Bool { store.localTrials.isEmpty && store.remotePRs.isEmpty && store.inboxList.isEmpty }

    @ViewBuilder
    private var toReviewSection: some View {
        let drafts = store.draftsToReview
        if !store.localTrials.isEmpty || !drafts.isEmpty {
            SectionHeader(title: "To review", count: store.localTrials.count + drafts.count)
            ForEach(store.localTrials) { trial in
                let snoozed = store.isSnoozed(.trial(trial.id))
                PRRow(
                    glyph: snoozed ? .snoozed : .trial, title: trial.title, project: store.project(for: .trial(trial.id)),
                    openProject: openProject, repo: URL(fileURLWithPath: trial.repoPath).lastPathComponent, branch: trial.branch,
                    date: trial.createdAt, isDimmed: snoozed, target: .trial(trial.id)
                ) { openReview(.trial(trial.id)) }
            }
            ForEach(drafts) { pr in
                let snoozed = store.isSnoozed(pr.target)
                PRRow(
                    glyph: snoozed ? .snoozed : Glyph(section: .draft), title: pr.title,
                    project: store.project(for: pr.target), openProject: openProject,
                    repo: pr.shortRepo, branch: pr.headRef,
                    date: pr.updatedAt, browserURL: pr.url, isDimmed: snoozed, target: pr.target
                ) { openReview(pr.target) }
            }
        }
    }

    /// Awaiting-review PRs the user marked as theirs to move; snoozed ones stay under Awaiting review.
    @ViewBuilder
    private var myTurnSection: some View {
        let prs = store.remotePRs.filter { $0.myTurn && !store.isSnoozed($0.target) }
        if !prs.isEmpty {
            SectionHeader(title: "My turn", count: prs.count)
            ForEach(prs) { pr in
                githubRow(pr)
            }
        }
    }

    /// Handled changes-requested PRs, then snoozed ones, sit dimmed under their own sub-headers at the bottom of the section.
    @ViewBuilder
    private func githubSection(_ section: PRSection) -> some View {
        let prs = store.remotePRs.filter { $0.section == section && !($0.myTurn && !store.isSnoozed($0.target)) }
        let snoozed = prs.filter { store.isSnoozed($0.target) }
        let handled = prs.filter { $0.handled && !store.isSnoozed($0.target) }
        if !prs.isEmpty {
            SectionHeader(title: section.title, count: prs.count)
            ForEach(prs.filter { !$0.handled && !store.isSnoozed($0.target) }) { pr in
                githubRow(pr)
            }
            if !handled.isEmpty {
                SectionHeader(title: "Handled", count: handled.count)
                    .padding(.leading, 24)
                ForEach(handled) { pr in
                    githubRow(pr)
                }
            }
            if !snoozed.isEmpty {
                SectionHeader(title: "Snoozed", count: snoozed.count)
                    .padding(.leading, 24)
                ForEach(snoozed) { pr in
                    githubRow(pr)
                }
            }
        }
    }

    private func githubRow(_ pr: RemotePR) -> some View {
        PRRow(
            glyph: store.isSnoozed(pr.target) ? .snoozed : Glyph(item: .pullRequest(pr)), title: pr.title, repo: pr.shortRepo,
            branch: pr.headRef, date: pr.updatedAt, hasConflicts: pr.hasConflicts,
            isDimmed: pr.handled || store.isSnoozed(pr.target), markToggle: markToggle(for: pr),
            target: pr.target
        ) { open(pr.url) }
    }

    private func markToggle(for pr: RemotePR) -> MarkToggle? {
        switch pr.section {
        case .changesRequested:
            let action = HandledAction(prs: [pr])
            return MarkToggle(title: action.title, symbol: action.symbol) { store.toggleHandled([pr]) }
        case .awaitingReview:
            let action = MyTurnAction(prs: [pr])
            return MarkToggle(title: action.title, symbol: action.symbol) { store.toggleMyTurn([pr]) }
        case .draft, .ciFailing, .readyToMerge:
            return nil
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let lastRefreshed = poller.lastRefreshed {
                Text("Updated \(lastRefreshed.formatted(date: .omitted, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if poller.isRefreshing || inbox.isRefreshing {
                ProgressView().controlSize(.small)
            } else {
                Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
                    .keyboardShortcut("r")
            }
            Button("Open \(AppName.display)", systemImage: "macwindow") { openMainWindow() }
                .keyboardShortcut("o")
            SettingsLink {
                Label("Settings", systemImage: "gearshape")
            }
            .keyboardShortcut(",")
            .simultaneousGesture(TapGesture().onEnded { NSApp.activate() })
            Button("Quit", systemImage: "power") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func refresh() {
        Task { await Refresh.all(poller: poller, inbox: inbox, hub: hub) }
    }

    private func openNotification(_ id: InboxItem.ID) {
        hub.navigation.openInbox(id)
        openMainWindow()
    }

    private func openReview(_ target: ReviewTarget) {
        hub.navigation.selection = target
        openMainWindow()
    }

    private func openProject(_ id: ProjectID) {
        hub.navigation.selectedProject = id
        openMainWindow()
    }

    private func openMainWindow() {
        openWindow(id: MainWindow.id)
        NSApp.activate()
        dismiss()
    }

    private func open(_ url: URL) {
        openURL(url)
        dismiss()
    }
}

private struct SectionHeader: View {
    let title: String
    let count: Int

    var body: some View {
        Text("\(title)  \(count)")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.top, 4)
    }
}

/// A row's mark: Handled on a changes-requested PR, My Turn on an awaiting-review one.
private struct MarkToggle {
    let title: String
    let symbol: String
    let toggle: () -> Void
}

private struct PRRow: View {
    let glyph: Glyph
    let title: String
    var project: Project?
    var openProject: ((ProjectID) -> Void)?
    let repo: String
    let branch: String
    let date: Date
    var hasConflicts = false
    var browserURL: URL?
    var isDimmed = false
    var markToggle: MarkToggle?
    var target: ReviewTarget?
    let action: () -> Void

    @Environment(QuickActionRunner.self) private var quickActions
    @Environment(\.openURL) private var openURL
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: glyph.symbol)
                .foregroundStyle(glyph.color)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .lineLimit(2)
                HStack(spacing: 4) {
                    if let project {
                        projectLink(project)
                        Text("·")
                    }
                    Text(repo)
                    Text("·")
                    Text(branch).lineLimit(1).truncationMode(.middle)
                    if hasConflicts {
                        GlyphImage(Octicon.gitMerge.symbol)
                            .foregroundStyle(.orange)
                            .help("Merge conflicts")
                    }
                    Spacer(minLength: 4)
                    Text(date.shortAge)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let target { RowNotificationLabel(target: target).font(.caption) }
                if let target, let run = quickActions.activeRun(for: target) {
                    Label(run.action.runningLabel, systemImage: run.action.symbol)
                        .font(.caption)
                        .foregroundStyle(run.phase == .blocked ? .orange : .blue)
                } else if let target, let launch = quickActions.launches[target] {
                    let title = launch.error == nil ? "Starting…" : "\(launch.action.title) didn't start"
                    Label(title, systemImage: launch.action.symbol)
                        .font(.caption)
                        .foregroundStyle(launch.error == nil ? .blue : .red)
                }
            }
            if let browserURL {
                Button("Open on GitHub", systemImage: "safari") { openURL(browserURL) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Open on GitHub")
            }
            if let markToggle {
                Button(markToggle.title, systemImage: markToggle.symbol, action: markToggle.toggle)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(markToggle.title)
                    .revealed(isHovered)
            }
        }
        .opacity(isDimmed ? 0.55 : 1)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .background(isHovered ? Color.primary.opacity(0.08) : .clear, in: .rect(cornerRadius: 6))
        .onHover { isHovered = $0 }
        .onTapGesture(perform: action)
        .contextMenu {
            if let markToggle {
                Button(markToggle.title, systemImage: markToggle.symbol, action: markToggle.toggle)
            }
            if let target {
                Divider()
                QuickActionMenu(target: target)
            }
        }
    }

    @ViewBuilder private func projectLink(_ project: Project) -> some View {
        if let openProject {
            Button(project.name) { openProject(project.id) }
                .buttonStyle(.plain)
                .fontWeight(.medium)
                .lineLimit(1)
                .help("Show the project and its notes")
        } else {
            Text(project.name).fontWeight(.medium).lineLimit(1)
        }
    }
}
