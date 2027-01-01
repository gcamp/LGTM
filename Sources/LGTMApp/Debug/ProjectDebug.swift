import AppKit
import SwiftUI
import WebKit

/// `projects`, `prs`, `storage` and `snapshot:project[:<id>]`.
@MainActor
enum ProjectDebug {
    static func run(_ command: String, app: DebugApp) async -> Bool {
        switch command {
        case "projects":
            await app.loadProjectState()
            printGrouping(app)
        case "prs":
            await printPullRequests()
        case "feedback":
            await printFeedback()
        case "storage":
            printStorage()
        case "snapshot:project":
            await snapshot(projectId: nil, app: app)
        default:
            guard command.hasPrefix("snapshot:project:") else { return false }
            await snapshot(projectId: String(command.dropFirst("snapshot:project:".count)), app: app)
        }
        return true
    }

    private static func printGrouping(_ app: DebugApp) {
        for suggestion in app.projects.suggestions {
            print("suggested “\(suggestion.name)” from \(suggestion.sessionId.prefix(8)): \(suggestion.members.map(\.key).joined(separator: ", "))")
        }
        let sidebar = app.store.sidebar
        for group in sidebar.groups {
            print("project “\(group.project.name)” [\(group.id)] \(group.items.count) items")
            for item in group.items { print("  \(item.member.key)  \(item.title)") }
        }
        print("PRs (no project): \(sidebar.loose.count)")
        for item in sidebar.loose { print("  \(item.member.key)  \(item.title)") }
    }

    /// The open PRs by section, as the menu bar lists them.
    private static func printPullRequests() async {
        do {
            let fetched = try await GitHubClient.fetchOpenPRs()
            let handled = HandledReviews.reconcile(fetched, records: HandledReviews.load()).prs
            let prs = MyTurnMarks.reconcile(handled, records: MyTurnMarks.load(), verdicts: MyTurnMarks.loadVerdicts()).prs
            for section in PRSection.allCases {
                let matching = prs.filter { $0.section == section }
                print("\(section.title): \(matching.count)")
                for pr in matching {
                    print("  \(pr.id)\(pr.hasConflicts ? " [conflicts]" : "")\(handledDetail(pr))\(pr.myTurnReason.map { " [my turn: \($0)]" } ?? "") \(pr.title)")
                }
            }
        } catch {
            print("error: \(error.userMessage)")
        }
    }

    private static func printFeedback() async {
        do {
            for pr in try await GitHubClient.fetchOpenPRs() {
                guard let feedback = pr.feedback else { continue }
                let answer: String
                do { answer = try await FeedbackJudge.askClaude(about: pr) ? "needs you" : "nothing to do" } catch { answer = "\(error)" }
                print("\(pr.id) [\(pr.section.title)] \(feedback.login) \(feedback.at.ISO8601Format()): \(answer)")
            }
        } catch {
            print("error: \(error.userMessage)")
        }
    }

    private static func handledDetail(_ pr: RemotePR) -> String {
        guard pr.section == .changesRequested else { return "" }
        let requested = pr.changesRequestedAt?.ISO8601Format() ?? "-"
        return " [requested \(requested) head \(pr.headOid?.prefix(8) ?? "-")\(pr.handled ? " handled" : "")]"
    }

    /// Where the database is, the rows of each table and how many the app decodes.
    private static func printStorage() {
        let db = Database.shared
        print("database: \(db.path)")
        let tables = (try? db.query("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")) ?? []
        for name in tables.compactMap({ $0.string("name") }) {
            let count = (try? db.query("SELECT count(*) AS n FROM \"\(name)\"").first?.int("n")) ?? nil
            print("  \(name): \(count.map(String.init) ?? "?")")
        }
        print("decoded: \(TrialStore.loadRecords().count) trials, \(ProjectStore.loadProjects().count) projects, "
            + "\((try? ReplyRecords.all().count) ?? 0) replies, \(HandledReviews.load().count) handled, \(SnoozedItems.load().count) snoozes, "
            + "\(InboxDoneMarks.load().count) inbox done, \(QuickActionRuns.load().count) runs, \(RepoLocator.cachedPaths().count) repo paths")
        for project in ProjectStore.loadProjects() {
            let notes = (try? Data(contentsOf: LGTMPaths.projectNotes(project.id)).count).map { "\($0) bytes" } ?? "missing"
            print("  project \(project.id): \(project.sessionIds.count) sessions, \(project.pullRequests.count) PRs, \(project.trialIds.count) trials, notes \(notes)")
        }
    }

    /// The project page (the first project without an id), its notes whole, its waiting tails expanded, then the filter popover.
    private static func snapshot(projectId requested: String?, app: DebugApp) async {
        let defaults = UserDefaults.standard
        let tailsKey = "expandedWaitingTails"
        defer {
            for key in [SidebarFilter.storageKey, tailsKey, Preferences.showsInboxKey] { defaults.removeObject(forKey: key) }
        }
        do {
            await app.loadProjectState()
            printGrouping(app)
            let store = app.store
            guard let projectId = requested ?? store.sidebar.groups.first?.id else { return print("no project to show") }
            if let filter = DebugEnvironment.filter {
                let value = filter == "needs-me" ? SidebarFilter(statuses: SidebarStatus.needsMe) : SidebarFilter(rawValue: filter)
                defaults.set(value.rawValue, forKey: SidebarFilter.storageKey)
                print("filter: \(value.summary)")
            }
            defaults.removeObject(forKey: tailsKey)
            if DebugEnvironment.hidesInbox { defaults.set(false, forKey: Preferences.showsInboxKey) }
            store.replyStore.start()
            app.hub.navigation.selectedProject = projectId
            if let search = DebugEnvironment.search { app.hub.navigation.sidebarQuery = search }
            let root = app.mainWindow(MainWindowState())
            let window = DebugSnapshot.window(root, size: NSSize(width: DebugEnvironment.width, height: DebugEnvironment.height))
            await app.hub.refresh()
            try await Task.sleep(for: .seconds(2))
            try await DebugSnapshot.wait(seconds: 10) { MarkdownPages.shownPagesAreReady }
            if !MarkdownPages.shownPagesAreReady { print("notes didn't load and measure in 10 s") }
            try await DebugSnapshot.capture(window, name: "project")
            try await snapshotNotes(in: window)
            let allTails = (store.sidebar.groups.map(\.id) + [SidebarLayout.looseKey]).joined(separator: "\n")
            defaults.set(allTails, forKey: tailsKey)
            try await DebugSnapshot.capture(window, name: "project-tails")
            window.orderOut(nil)
            try await snapshotNewThread(projectId, app: app)
            try await snapshotFilterPopover(root)
            if DebugEnvironment.snapshotsSnooze {
                try await snapshotSnoozePicker(root, store: store, project: projectId)
            }
        } catch {
            print("error: \(error)")
        }
    }

    /// The New Thread window, and the repos it offers.
    private static func snapshotNewThread(_ projectId: ProjectID, app: DebugApp) async throws {
        await app.projects.refreshCheckouts()
        if let group = app.store.allProjects.groups.first(where: { $0.id == projectId }) {
            let checkouts = app.projects.threadCheckouts(for: group)
            print("new thread: \(checkouts.own.map(\.name)), then \(checkouts.others.count) others")
        }
        let form = ProjectThreadWindow(request: ProjectThreadRequest(project: projectId))
            .environment(app.store).environment(app.projects).environment(app.quickActions)
        let window = DebugSnapshot.window(form, size: NSSize(width: 480, height: 340))
        try await DebugSnapshot.capture(window, name: "new-thread")
        window.orderOut(nil)
    }

    /// The notes whole, however far they run past the window, in each appearance.
    private static func snapshotNotes(in window: NSWindow) async throws {
        guard let webView = MarkdownPages.shownWebViews.first(where: { $0.window === window }) else { return }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(800))
            let image = try await webView.takeSnapshot(configuration: nil)
            try DebugSnapshot.write(image.cgImage(forProposedRect: nil, context: nil, hints: nil).map(NSBitmapImageRep.init),
                to: DebugSnapshot.path("project-notes-\(name)"))
        }
        print("wrote \(DebugSnapshot.path("project-notes-{light,dark}"))")
    }

    /// The main window again with the filter popover open, and the popover's own window.
    private static func snapshotFilterPopover(_ root: some View) async throws {
        DebugUI.showsFilterPopover = true
        defer { DebugUI.showsFilterPopover = false }
        let window = DebugSnapshot.window(root)
        try await Task.sleep(for: .seconds(2))
        guard let popover = DebugSnapshot.popover() else { return print("no popover window") }
        try await DebugSnapshot.capture([.init(name: "filter-window", window: window), .init(name: "filter-popover", window: popover)])
        window.orderOut(nil)
    }

    /// The project alone expanded with its hover controls shown, then the snooze picker in each of its modes.
    private static func snapshotSnoozePicker(_ root: some View, store: AppStore, project: ProjectID) async throws {
        let defaults = UserDefaults.standard
        let collapsedKey = "collapsedProjects"
        let collapsed = defaults.string(forKey: collapsedKey)
        defaults.set(store.sidebar.groups.map(\.id).filter { $0 != project }.joined(separator: "\n"), forKey: collapsedKey)
        DebugUI.forcesHover = true
        defer {
            DebugUI.forcesHover = false
            defaults.set(collapsed, forKey: collapsedKey)
        }
        let window = DebugSnapshot.window(root)
        try await Task.sleep(for: .seconds(2))
        try await DebugSnapshot.capture(window, name: "snooze-window")
        window.orderOut(nil)
        guard let target = store.sidebar.groups.first(where: { $0.id == project })?.items.first?.target else { return }
        let modes: [(String, SnoozePickerMode, CGFloat)] = [("presets", .presets, 290), ("date", .date, 420), ("blocker", .blocker, 200)]
        for (name, mode, height) in modes {
            let picker = SnoozePicker(subjects: [.review(target)], mode: mode, note: "waiting on Juan's deploy") {}.environment(store)
            let shown = DebugSnapshot.window(picker, size: NSSize(width: 300, height: height))
            try await DebugSnapshot.capture(shown, name: "snooze-\(name)")
            shown.orderOut(nil)
        }
    }
}
