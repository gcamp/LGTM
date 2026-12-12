import AppKit
import Foundation
import SwiftUI
import WebKit

/// PRDESK_DEBUG=review:<target> prints the diff and formatted review; snapshot:<target> renders the main window offscreen
/// with <target> selected, comments on a trial and writes /tmp/prdesk-snapshot-*.png. PRDESK_DEBUG_SEND=1 then prints the
/// review, =live really delivers it; PRDESK_DEBUG_WAIT=<s> waits for Claude's reply and PRDESK_DEBUG_FOLLOWUP=<text> replies;
/// watch prints live trials; send:<cwd>:<text> delivers <text> live to the only session in <cwd>; handled-check
/// exercises the handled-mark rules on synthetic PRs. <target> is trial:<id> or pr:<owner/name>#<n>.
/// projects prints the sidebar grouping and suggestions; snapshot:project[:<id>] renders a project page (the first
/// project without an id). PRDESK_DEBUG_ACCEPT=1 accepts every suggestion first, only when LGTM_HOME points at a copy.
/// PRDESK_DEBUG_FILTER=needs-me filters the sidebar of a project snapshot, which also renders every waiting tail expanded
/// and the filter popover open; PRDESK_DEBUG_NO_INBOX=1 hides the inbox so the projects fit. PRDESK_DEBUG_HANDLE=1 toggles a
/// changes-requested PR's handled mark after its snapshot and renders it again, only when LGTM_HOME points at a copy.
/// A PR's snapshot renders its Conversation view, expanded with PRDESK_DEBUG_EXPAND=1 and scrolled by
/// PRDESK_DEBUG_SCROLL=<px>, then its Changes view.
/// PRDESK_DEBUG_SNOOZE=1 also renders the project alone with hover controls shown, and the snooze picker's modes.
/// inbox prints the GitHub notifications inbox, then the read/done `gh` commands it would run, without running them.
/// snapshot:inbox renders the inbox, rows with and without hover, and the first thread opened, read-only.
/// claude-health runs the read-only Claude Code check and snapshots its Settings section.
/// storage prints where the database is, how many rows each table holds and how many the app decodes, read-only.
/// inbox-shelf loads a read thread's page, prints its notification bar's forms and presses Done with GitHub blocked;
/// run it from a copy of LGTM.app so the web view is signed in.
@MainActor
enum DebugCommands {
    static func runIfRequested(
        store: AppStore, trialStore: TrialStore, poller: PRPoller, inbox: InboxPoller, hub: ReviewHub, projects: ProjectStore,
        quickActions: QuickActionRunner
    ) {
        guard let command = ProcessInfo.processInfo.environment["PRDESK_DEBUG"] else { return }
        Task {
            if command == "inbox" {
                await printInbox(inbox, store: store)
            } else if command == "projects" {
                await loadProjectState(store: store, projects: projects, inbox: inbox)
                printGrouping(store: store, projects: projects)
            } else if command == "inbox-shelf" {
                await InboxSnapshot.dumpShelf(store: store, inbox: inbox)
            } else if command == "snapshot:inbox" {
                await InboxSnapshot.run(
                    store: store, poller: poller, inbox: inbox, hub: hub, projects: projects, quickActions: quickActions)
            } else if command == "snapshot:project" || command.hasPrefix("snapshot:project:") {
                await snapshotProject(String(command.dropFirst("snapshot:project".count).drop { $0 == ":" }), store: store, poller: poller, inbox: inbox, hub: hub, projects: projects, quickActions: quickActions)
            } else if command == "watch" {
                await watch(store: store, trialStore: trialStore)
            } else if command.hasPrefix("review:"), let target = parseTarget(String(command.dropFirst("review:".count))) {
                await printReview(for: target)
            } else if command.hasPrefix("snapshot:"), let target = parseTarget(String(command.dropFirst("snapshot:".count))) {
                await snapshot(
                    target, store: store, poller: poller, inbox: inbox, hub: hub, projects: projects, quickActions: quickActions)
            } else if command == "handled-check" {
                checkHandledRules()
            } else if command == "storage" {
                printStorage()
            } else if command == "claude-health" {
                await ClaudeHealthDebug.run(hub: hub)
            } else if command.hasPrefix("send:") {
                await sendLive(String(command.dropFirst("send:".count)))
            } else if await MergeDebugCommands.run(command, store: store, poller: poller, projects: projects, inbox: inbox) {
                // Handled there.
            } else if await QuickActionDebug.run(command, projects: projects) {
                // Handled there.
            } else if await ReviewerDebugCommands.run(
                command, store: store, poller: poller, inbox: inbox, hub: hub, projects: projects, quickActions: quickActions)
            {
                // Handled there.
            } else {
                print("Unknown PRDESK_DEBUG command: \(command)")
            }
            exit(0)
        }
    }

    static func parseTarget(_ string: String) -> ReviewTarget? {
        if string.hasPrefix("trial:") { return .trial(String(string.dropFirst("trial:".count))) }
        guard string.hasPrefix("pr:") else { return nil }
        let parts = string.dropFirst("pr:".count).split(separator: "#")
        guard parts.count == 2, let number = Int(parts[1]) else { return nil }
        return .pullRequest(repo: String(parts[0]), number: number)
    }

    private static func printReview(for target: ReviewTarget) async {
        do {
            let context = try await ReviewContext.resolve(target)
            print("title: \(context.title)\nbranch: \(context.branch) base: \(context.baseRef)")
            print("repo: \(context.repoPath ?? "-") workdir: \(context.workingDirectory ?? "-") session: \(context.sessionId ?? "-")")
            for mode in [DiffMode.full, .sinceLastReview] {
                let diff = try await DiffLoader.load(context, mode: mode)
                let files = diff.patch.components(separatedBy: "\ndiff --git ").count - (diff.patch.isEmpty ? 1 : 0)
                print("[\(mode.rawValue)] -> \(diff.mode.rawValue): \(diff.source), \(files) files, \(diff.patch.utf8.count) bytes, since-last-review available: \(diff.canShowSinceLastReview)")
            }
            let draft = ReviewDraft.load(for: target)
            print("----- formatted review -----")
            print(ReviewFormatter.message(
                for: context, overall: draft.overallComment, comments: draft.pendingComments, followUps: draft.pendingFollowUps,
                threads: draft.comments))
        } catch {
            print("error: \(error)")
        }
    }

    private static func sendLive(_ argument: String) async {
        let parts = argument.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return print("usage: PRDESK_DEBUG=send:<cwd>:<text>") }
        let context = ReviewContext(
            target: .trial("debug"), title: "debug", body: "", branch: "", baseRef: "", repoPath: nil,
            workingDirectory: parts[0], sessionId: nil, reviewedHead: nil, pullRequest: nil, trial: nil)
        do {
            let session = try await LiveSessionDelivery().send(parts[1], to: context)
            print("sent to \(session.displayName) (pid \(session.pid), session \(session.sessionId))")
        } catch {
            print("error: \((error as? LocalizedError)?.errorDescription ?? String(describing: error))")
        }
    }

    private static func printStorage() {
        let db = Database.shared
        print("database: \(db.path)")
        let tables = (try? db.query("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")) ?? []
        for name in tables.compactMap({ $0.string("name") }) {
            let count = (try? db.query("SELECT count(*) AS n FROM \"\(name)\"").first?.int("n")) ?? nil
            print("  \(name): \(count.map(String.init) ?? "?")")
        }
        // What the app decodes from those rows.
        print("decoded: \(TrialStore.loadRecords().count) trials, \(ProjectStore.loadProjects().count) projects, "
            + "\((try? ReplyRecords.all().count) ?? 0) replies, \(HandledReviews.load().count) handled, \(SnoozedItems.load().count) snoozes, "
            + "\(InboxDoneMarks.load().count) inbox done, \(QuickActionRuns.load().count) runs, \(RepoLocator.cachedPaths().count) repo paths")
        for project in ProjectStore.loadProjects() {
            let notes = (try? Data(contentsOf: LGTMPaths.projectNotes(project.id)).count).map { "\($0) bytes" } ?? "missing"
            print("  project \(project.id): \(project.sessionIds.count) sessions, \(project.pullRequests.count) PRs, \(project.trialIds.count) trials, notes \(notes)")
        }
    }

    private static func checkHandledRules() {
        let review = Date(timeIntervalSince1970: 1_800_000_000)
        let record = HandledRecord(reviewSubmittedAt: review, headOid: "aaa", handledAt: review)
        let pushed = syntheticPR(1, section: .changesRequested, requestedAt: review, head: "bbb")
        let rereviewed = syntheticPR(2, section: .changesRequested, requestedAt: review.addingTimeInterval(60), head: "aaa")
        let ciFailing = syntheticPR(3, section: .ciFailing, requestedAt: review, head: "aaa")
        let records = [pushed.id: record, rereviewed.id: record, ciFailing.id: record, "o/r#99": record]
        let result = HandledReviews.reconcile([pushed, rereviewed, ciFailing], records: records)
        let handled = Set(result.prs.filter(\.handled).map(\.id))
        let checks: [(String, Bool)] = [
            ("new commit alone keeps it handled", handled.contains(pushed.id) && result.records[pushed.id] != nil),
            ("newer review reopens it", !handled.contains(rereviewed.id) && result.reopened == [rereviewed.id]),
            ("reopened record is dropped", result.records[rereviewed.id] == nil),
            ("handled only applies in Changes requested", !handled.contains(ciFailing.id) && result.records[ciFailing.id] != nil),
            ("closed PR record is pruned", result.records["o/r#99"] == nil),
            ("handled PR leaves the attention count", !result.prs[0].needsAttention && result.prs[1].needsAttention),
            ("record without a date reopens on any review", HandledRecord(reviewSubmittedAt: nil, headOid: nil, handledAt: review).isSuperseded(by: review)),
            ("no outstanding review keeps it", !record.isSuperseded(by: nil)),
        ]
        for (name, passed) in checks { print("\(passed ? "PASS" : "FAIL") \(name)") }
    }

    private static func syntheticPR(_ number: Int, section: PRSection, requestedAt: Date, head: String) -> RemotePR {
        RemotePR(
            repo: "o/r", number: number, title: "PR \(number)", url: URL(string: "https://github.com/o/r/pull/\(number)")!,
            headRef: "b\(number)", isDraft: false, section: section, updatedAt: requestedAt, headOid: head,
            changesRequestedAt: requestedAt)
    }

    private static func watch(store: AppStore, trialStore: TrialStore) async {
        let seconds = Double(ProcessInfo.processInfo.environment["PRDESK_DEBUG_SECONDS"] ?? "") ?? 20
        trialStore.start()
        let changes = StoreChangeObserver(reloads: [trialStore.scheduleReload])
        changes.start()
        defer { withExtendedLifetime(changes) {} }
        var last: [LocalTrial]?
        let deadline = Date.now.addingTimeInterval(seconds)
        while Date.now < deadline {
            if store.localTrials != last {
                last = store.localTrials
                print("trials: \(store.localTrials.map { "\($0.id) “\($0.title)”" })")
                fflush(stdout)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Clicks line 2 of the longest file, shift-clicks line 4, types a comment and saves it, then snapshots.
    private static let simulatedComment = """
        const counts = [...document.querySelectorAll('section.file')].map((s) => s.querySelectorAll('tr.line').length);
        const longest = counts.indexOf(Math.max(...counts));
        function rows() { return document.querySelectorAll(`tr.line[data-f="${longest}"]`); }
        rows()[1].dispatchEvent(new MouseEvent('click', { bubbles: true }));
        rows()[3].dispatchEvent(new MouseEvent('click', { bubbles: true, shiftKey: true }));
        document.getElementById('new-text').value = commentText;
        document.querySelector('[data-action="save-new"]').click();
        rows()[0].dispatchEvent(new MouseEvent('click', { bubbles: true }));
        return document.querySelectorAll('.comment').length;
        """

    /// Real trials, PRs and projects, read-only unless PRDESK_DEBUG_ACCEPT=1 on a LGTM_HOME copy.
    static func loadProjectState(store: AppStore, projects: ProjectStore, inbox: InboxPoller) async {
        store.localTrials = await TrialStore.loadLiveTrials()
        await inbox.refresh()
        let fetched = (try? await GitHubClient.fetchOpenPRs()) ?? []
        store.remotePRs = HandledReviews.reconcile(fetched, records: HandledReviews.load()).prs
        projects.reload()
        let start = Date.now
        await projects.refreshIndex()
        print("indexed transcripts in \(String(format: "%.1f", Date.now.timeIntervalSince(start)))s")
        let environment = ProcessInfo.processInfo.environment
        guard environment["PRDESK_DEBUG_ACCEPT"] == "1" else { return }
        guard environment["LGTM_HOME"] != nil else { return print("PRDESK_DEBUG_ACCEPT needs LGTM_HOME, to keep the real database untouched") }
        for suggestion in projects.suggestions {
            print("accepting “\(suggestion.name)” (\(suggestion.members.count) items)")
            _ = projects.accept(suggestion, name: suggestion.name)
        }
    }

    /// Read-only: prints the mapped inbox, then the `gh` commands read and done would run, without running them.
    private static func printInbox(_ inbox: InboxPoller, store: AppStore) async {
        inbox.dryRun = true
        let start = Date.now
        await inbox.refresh()
        if let error = inbox.lastError { return print("error: \(error)") }
        print("\(store.inbox.count) listed, \(store.unreadInbox.count) unread, in \(String(format: "%.1f", Date.now.timeIntervalSince(start)))s")
        for item in store.inbox {
            let details = item.details.map { "\($0.state.label)\($0.ci.map { ", \($0.label)" } ?? "")\($0.author.map { ", by \($0)" } ?? "")" } ?? "-"
            print("  [\(item.id)] \(item.reasonLabel) · \(item.location) · \(item.kind) · \(details)\n    \(item.title)\n    \(item.url)")
        }
        let reasons = Dictionary(grouping: store.inbox, by: \.reasonLabel).mapValues(\.count)
        print("by reason: \(reasons.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
        let ci = Dictionary(grouping: store.inbox.compactMap(\.visibleCI), by: \.label).mapValues(\.count)
        print("CI: \(ci.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
        let before = Date.now
        await inbox.refresh()
        print("second poll: \(inbox.lastPollChanged ? "changed" : "not modified (304)"), \(store.inbox.count) items in \(String(format: "%.1f", Date.now.timeIntervalSince(before)))s")
        guard let first = store.inbox.first else { return }
        await inbox.markRead([first]).value
        print("after mark read: \(first.id) unread=\(inbox.item(first.id)?.unread.description ?? "gone")")
        await inbox.markDone([first]).value
        print("after mark done: \(first.id) \(inbox.item(first.id) == nil ? "removed" : "still listed"), \(store.inbox.count) left")
        await inbox.markAllDone().value
        print("after mark all done: \(store.inbox.count) left")
    }

    private static func printGrouping(store: AppStore, projects: ProjectStore) {
        for suggestion in projects.suggestions {
            print("suggested “\(suggestion.name)” from \(suggestion.sessionId.prefix(8)): \(suggestion.members.map(\.key).joined(separator: ", "))")
        }
        let sidebar = store.sidebar
        for group in sidebar.groups {
            print("project “\(group.project.name)” [\(group.id)] \(group.items.count) items")
            for item in group.items { print("  \(item.member.key)  \(item.title)") }
        }
        print("PRs (no project): \(sidebar.loose.count)")
        for item in sidebar.loose { print("  \(item.member.key)  \(item.title)") }
    }

    private static func snapshotProject(
        _ id: String, store: AppStore, poller: PRPoller, inbox: InboxPoller, hub: ReviewHub, projects: ProjectStore,
        quickActions: QuickActionRunner
    ) async {
        do {
            await loadProjectState(store: store, projects: projects, inbox: inbox)
            printGrouping(store: store, projects: projects)
            guard let projectId = id.isEmpty ? store.sidebar.groups.first?.id : id else { return print("no project to show") }
            // PRDESK_DEBUG_FILTER=needs-me (or comma-separated statuses) snapshots the sidebar filtered.
            if let filter = ProcessInfo.processInfo.environment["PRDESK_DEBUG_FILTER"] {
                let value = filter == "needs-me" ? SidebarFilter(statuses: SidebarStatus.needsMe) : SidebarFilter(rawValue: filter)
                UserDefaults.standard.set(value.rawValue, forKey: SidebarFilter.storageKey)
                print("filter: \(value.summary)")
            }
            let defaults = UserDefaults.standard
            let tailsKey = "expandedWaitingTails"
            defaults.removeObject(forKey: tailsKey)
            if ProcessInfo.processInfo.environment["PRDESK_DEBUG_NO_INBOX"] == "1" { defaults.set(false, forKey: Preferences.showsInboxKey) }
            defer {
                for key in [SidebarFilter.storageKey, tailsKey, Preferences.showsInboxKey] { defaults.removeObject(forKey: key) }
            }
            store.replyStore.start()
            hub.selectedProject = projectId
            let state = MainWindowState()
            let root = MainWindow(state: state).environment(store).environment(poller).environment(inbox).environment(hub).environment(projects)
                .environment(quickActions)
            let window = offscreenWindow(root)
            await hub.refresh()
            try await Task.sleep(for: .seconds(2))
            try await captureBoth(window, state: state, name: "project-")
            defaults.set((store.sidebar.groups.map(\.id) + ["prs"]).joined(separator: "\n"), forKey: tailsKey)
            try await captureBoth(window, state: state, name: "project-tails-")
            window.orderOut(nil)
            try await snapshotFilterPopover(root)
            if ProcessInfo.processInfo.environment["PRDESK_DEBUG_SNOOZE"] == "1" {
                defaults.set((store.sidebar.groups.map(\.id) + ["prs"]).joined(separator: "\n"), forKey: tailsKey)
                try await snapshotSnoozePicker(root, store: store, project: projectId)
            }
        } catch {
            print("error: \(error)")
        }
    }

    /// The main window again with the filter popover open, and the popover's own window.
    private static func snapshotFilterPopover(_ root: some View) async throws {
        DebugFilter.showsPopover = true
        defer { DebugFilter.showsPopover = false }
        let window = offscreenWindow(root)
        try await Task.sleep(for: .seconds(2))
        guard let popover = NSApp.windows.first(where: { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }) else {
            return print("no popover window")
        }
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            popover.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(800))
            for (name, shown) in [("filter-window", window), ("filter-popover", popover)] {
                try await bitmap(of: shown, webView: nil)?.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: "/tmp/prdesk-snapshot-\(name)-\(appearanceName).png"))
            }
        }
        print("wrote /tmp/prdesk-snapshot-filter-{window,popover}-{light,dark}.png")
    }

    /// The project alone expanded with its hover controls shown, then the snooze picker in each of its modes.
    private static func snapshotSnoozePicker(_ root: some View, store: AppStore, project: ProjectID) async throws {
        let defaults = UserDefaults.standard
        let collapsedKey = "collapsedProjects"
        let collapsed = defaults.string(forKey: collapsedKey)
        defaults.set(store.sidebar.groups.map(\.id).filter { $0 != project }.joined(separator: "\n"), forKey: collapsedKey)
        DebugHover.forced = true
        defer {
            DebugHover.forced = false
            defaults.set(collapsed, forKey: collapsedKey)
        }
        let window = offscreenWindow(root)
        try await Task.sleep(for: .seconds(2))
        try await captureAppearances(window, name: "snooze-window")
        window.orderOut(nil)
        guard let target = store.sidebar.groups.first(where: { $0.id == project })?.items.first?.target else { return }
        let modes: [(String, SnoozePickerMode, CGFloat)] = [("presets", .presets, 290), ("date", .date, 420), ("blocker", .blocker, 200)]
        for (name, mode, height) in modes {
            let picker = SnoozePicker(targets: [target], mode: mode, note: "waiting on Juan's deploy") {}.environment(store)
            let shown = offscreenWindow(picker, size: NSSize(width: 300, height: height))
            try await captureAppearances(shown, name: "snooze-\(name)")
            shown.orderOut(nil)
        }
    }

    private static func captureAppearances(_ window: NSWindow, name: String) async throws {
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(800))
            try await bitmap(of: window, webView: nil)?.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: "/tmp/prdesk-snapshot-\(name)-\(appearanceName).png"))
        }
        print("wrote /tmp/prdesk-snapshot-\(name)-{light,dark}.png")
    }

    static func offscreenWindow(_ root: some View, size: NSSize = NSSize(width: 1500, height: 920)) -> NSWindow {
        let hosting = NSHostingController(rootView: root)
        hosting.sceneBridgingOptions = .all
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -4000, y: 0), size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentViewController = hosting
        window.setContentSize(size)
        window.orderBack(nil)
        return window
    }

    private static func snapshot(
        _ target: ReviewTarget, store: AppStore, poller: PRPoller, inbox: InboxPoller, hub: ReviewHub, projects: ProjectStore,
        quickActions: QuickActionRunner
    ) async {
        do {
            store.replyStore.start()
            await loadProjectState(store: store, projects: projects, inbox: inbox)
            if case .pullRequest(let repo, let number) = target, !store.remotePRs.contains(where: { $0.repo == repo && $0.number == number }) {
                store.remotePRs.append(try await remoteDraft(repo: repo, number: number))
            }
            hub.selection = target
            let state = MainWindowState()
            let root = MainWindow(state: state).environment(store).environment(poller).environment(inbox).environment(hub).environment(projects)
                .environment(quickActions)
            // PRDESK_DEBUG_WIDTH=<pt> renders a narrower window, e.g. 1000 for the minimum.
            let width = Double(ProcessInfo.processInfo.environment["PRDESK_DEBUG_WIDTH"] ?? "") ?? 1500
            let window = offscreenWindow(root, size: NSSize(width: width, height: 920))

            let model = hub.model(for: target)
            let deadline = Date.now.addingTimeInterval(60)
            while (model.diff == nil || model.files.isEmpty) && model.errorMessage == nil && Date.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
            guard model.diff != nil else { throw ReviewError.missingTrial(model.errorMessage ?? "no diff") }
            await hub.refresh()
            try await Task.sleep(for: .seconds(1.5))
            print("files: \(model.files.count), current file: \(model.currentFileIndex.map(String.init) ?? "-"), status: \(hub.status(for: target))")
            let environment = ProcessInfo.processInfo.environment
            if case .trial = target {
                let text = environment["PRDESK_DEBUG_COMMENT"] ?? "Simulated comment"
                let cards = try await state.page.webView.callAsyncJavaScript(
                    simulatedComment, arguments: ["commentText": text], contentWorld: .page)
                print("comment cards on page: \(cards ?? "nil"), model comments: \(model.comments.map(\.location))")
            }
            if model.pullRequestRef != nil {
                try await snapshotPanes(model, window: window, state: state)
            } else {
                try await captureBoth(window, state: state, name: "")
            }
            if environment["PRDESK_DEBUG_HANDLE"] == "1", let pr = store.handleablePR(target) {
                guard environment["LGTM_HOME"] != nil else { return print("PRDESK_DEBUG_HANDLE needs LGTM_HOME, to keep the real database untouched") }
                let before = store.attentionCount(countingInbox: false)
                store.toggleHandled([pr])
                let after = store.handleablePR(target)?.handled == true
                print("toggled handled: \(pr.handled) -> \(after), attention \(before) -> \(store.attentionCount(countingInbox: false))")
                try await Task.sleep(for: .seconds(1))
                try await captureBoth(window, state: state, name: "handled-")
            }
            guard let send = environment["PRDESK_DEBUG_SEND"] else { return }
            if send != "live" { ReviewDeliveries.current = PrintDelivery() }
            let sent = await model.sendReview()
            printDelivery(model, sent: sent)
            let wait = Double(environment["PRDESK_DEBUG_WAIT"] ?? "") ?? 0
            guard wait > 0 else { return }
            await waitForReplies(model, beyond: model.draft.delivery?.replyCountAtSend ?? 0, seconds: wait)
            try await captureBoth(window, state: state, name: "replied-")
            guard let followUp = environment["PRDESK_DEBUG_FOLLOWUP"], let thread = model.comments.first(where: \.isSent) else { return }
            let before = model.replies.count
            model.addFollowUp(to: thread.id, text: followUp, sendNow: false)
            await model.sendFollowUps(on: thread.id)
            printDelivery(model, sent: model.draft.pendingFollowUps.isEmpty)
            await waitForReplies(model, beyond: before, seconds: wait)
            try await captureBoth(window, state: state, name: "followup-")
        } catch {
            print("error: \(error)")
        }
    }

    /// The Conversation view once its timeline loads, scrolled by PRDESK_DEBUG_SCROLL=<px> when set, then Changes.
    private static func snapshotPanes(_ model: ReviewModel, window: NSWindow, state: MainWindowState) async throws {
        let deadline = Date.now.addingTimeInterval(30)
        while model.conversation.conversation == nil && model.conversation.errorMessage == nil && Date.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        let conversation = model.conversation.conversation
        print("conversation: \(conversation?.items.count ?? 0) items, \(conversation?.unresolvedThreads ?? 0) unresolved, error: \(model.conversation.errorMessage ?? "-")")
        for item in conversation?.items.prefix(12) ?? [] {
            print("  \(item.at.formatted(date: .abbreviated, time: .shortened)) \(item.kind.rawValue) \(item.actor?.login ?? "-")\(item.actor?.isBot == true ? " [bot]" : "") \(item.verdict ?? "") threads: \(item.threads.count) commits: \(item.commits.count)")
        }
        state.show(.conversation, for: model)
        try await Task.sleep(for: .seconds(1.5))
        if ProcessInfo.processInfo.environment["PRDESK_DEBUG_EXPAND"] == "1" {
            _ = try await state.page.webView.callAsyncJavaScript(expandAll, arguments: [:], contentWorld: .page)
        }
        if let scroll = ProcessInfo.processInfo.environment["PRDESK_DEBUG_SCROLL"] {
            _ = try await state.page.webView.callAsyncJavaScript(
                "document.getElementById('main').scrollTop = Number(scroll)", arguments: ["scroll": scroll], contentWorld: .page)
        }
        try await captureBoth(window, state: state, name: "conversation-")
        if ProcessInfo.processInfo.environment["PRDESK_DEBUG_WEBPANE"] == "1" {
            try await snapshotWebPane(model, window: window, state: state)
        }
        state.show(.changes, for: model)
        try await Task.sleep(for: .seconds(1))
        try await captureBoth(window, state: state, name: "changes-")
    }

    /// Clicks the timeline's first "Open on GitHub" and snapshots the page it opens over the review.
    private static func snapshotWebPane(_ model: ReviewModel, window: NSWindow, state: MainWindowState) async throws {
        let clicked = try await state.page.webView.callAsyncJavaScript(
            "const link = document.querySelector('a.gh'); if (link) link.click(); return link ? link.href : null",
            arguments: [:], contentWorld: .page)
        print("clicked: \(clicked ?? "no link")")
        let deadline = Date.now.addingTimeInterval(20)
        while (!state.isShowingWebPage(of: model) || state.reviewBrowser.isLoading) && Date.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        print("web page: \(state.reviewBrowser.currentURL?.absoluteString ?? "-"), shown: \(state.isShowingWebPage(of: model))")
        try await Task.sleep(for: .seconds(1))
        try await captureBoth(window, state: state, name: "webpane-", webView: state.reviewBrowser.webView)
        state.closeWebPage()
        try await Task.sleep(for: .seconds(1))
        print("back to review: \(!state.isShowingWebPage(of: model))")
    }

    /// Each click re-renders its section, so find the next folded body every time.
    private static let expandAll = """
        for (let i = 0; i < 100; i++) {
          const button = [...document.querySelectorAll('button.more')].find((b) => b.textContent === 'Show more');
          if (!button) break;
          button.click();
        }
        """

    static func captureBoth(_ window: NSWindow, state: MainWindowState, name: String, webView: WKWebView? = nil) async throws {
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(800))
            try await capture(window, webView: webView ?? state.page.webView, to: "/tmp/prdesk-snapshot-\(name)\(appearanceName).png")
        }
        print("wrote /tmp/prdesk-snapshot-\(name){light,dark}.png")
    }

    private static func printDelivery(_ model: ReviewModel, sent: Bool) {
        let record = model.draft.delivery
        print("sent: \(sent), route: \(record?.route.rawValue ?? "-"), session: \(record?.sessionName ?? "-") \(model.deliverySessionId ?? "-"), job: \(record?.run?.jobId ?? "-"), failure: \(record?.failure ?? "-")")
        fflush(stdout)
    }

    private static func waitForReplies(_ model: ReviewModel, beyond count: Int, seconds: Double) async {
        let deadline = Date.now.addingTimeInterval(seconds)
        while model.replies.count <= count && Date.now < deadline {
            try? await Task.sleep(for: .seconds(1))
        }
        // Claude may append a reply per comment; give the rest a moment.
        try? await Task.sleep(for: .seconds(3))
        print("replies: \(model.replies.map { "[\($0.comment ?? "overall")] \($0.body.prefix(120))" }), phase: \(String(describing: model.deliveryPhase))")
        fflush(stdout)
    }

    /// A draft that isn't the user's own, so it can be snapshotted read-only.
    private static func remoteDraft(repo: String, number: Int) async throws -> RemotePR {
        struct View: Decodable {
            var title: String
            var url: URL
            var headRefName: String
            var updatedAt: Date
        }
        let json = try await Shell.run(["gh", "pr", "view", "\(number)", "-R", repo, "--json", "title,url,headRefName,updatedAt"])
        let view = try StateCoding.decoder().decode(View.self, from: Data(json.utf8))
        return RemotePR(
            repo: repo, number: number, title: view.title, url: view.url, headRef: view.headRefName, isDraft: true,
            section: .draft, updatedAt: view.updatedAt)
    }

    /// The window's own drawing plus the web view, which renders out of process and `cacheDisplay` leaves blank.
    private static func capture(_ window: NSWindow, webView: WKWebView, to path: String) async throws {
        try await bitmap(of: window, webView: webView)?.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: path))
    }

    static func bitmap(of window: NSWindow, webView: WKWebView?) async throws -> NSBitmapImageRep? {
        guard let frameView = window.contentView?.superview,
              let bitmap = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds)
        else { return nil }
        frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
        // A project page has no diff, so the web view isn't in the window.
        guard let webView, webView.window != nil else { return bitmap }
        let page = try await webView.takeSnapshot(configuration: nil)
        var rect = webView.convert(webView.bounds, to: frameView)
        if frameView.isFlipped { rect.origin.y = frameView.bounds.height - rect.maxY }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        page.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap
    }
}

/// Prints instead of delivering, so debug runs leave the clipboard and sessions alone.
private struct PrintDelivery: ReviewDelivery {
    func deliver(_ message: String, to context: ReviewContext) async throws -> DeliveryResult {
        print("----- delivered -----\n\(message)\n---------------------")
        return .live(name: "debug", sessionId: context.sessionId ?? "none", jobId: nil)
    }
}
