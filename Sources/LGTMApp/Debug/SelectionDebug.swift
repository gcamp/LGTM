import AppKit
import SwiftUI

/// `bench:inbox-done`, `bench:sidebar`, and `bench:selection`: the main window offscreen, then each project and the first reviews
/// selected in turn, timing how long the main thread stays busy before the sidebar and detail show the new selection.
@MainActor
enum SelectionDebug {
    static func run(_ command: String, app: DebugApp) async -> Bool {
        if command == "bench:inbox-done" {
            await benchInboxDone(app)
            return true
        }
        if command == "bench:sidebar" {
            await benchSidebar(app)
            return true
        }
        guard command == "bench:selection" else { return false }
        await app.loadProjectState()
        app.store.replyStore.start()
        let window = DebugSnapshot.window(app.mainWindow(MainWindowState()))
        await app.hub.refresh()
        try? await Task.sleep(for: .seconds(3))
        let sidebar = app.store.sidebar
        let projects = sidebar.groups.map { SidebarSelection.project($0.id) }
        let reviews = (sidebar.groups.flatMap(\.items) + sidebar.loose).prefix(projects.count).map { SidebarSelection.review($0.target) }
        print("\(sidebar.groups.count) projects, \(sidebar.groups.flatMap(\.items).count + sidebar.loose.count) items, \(app.store.inbox.count) inbox")
        fflush(stdout)
        var fromProject = Samples()
        var fromReview = Samples()
        let mode = DebugEnvironment.benchFrom
        for _ in 0..<DebugEnvironment.rounds {
            if mode != "review" {
                for project in projects { fromProject.add(await time { app.hub.navigation.selectedItems = [project] }) }
            }
            if mode != "project" {
                for (project, review) in zip(projects, reviews) {
                    _ = await time { app.hub.navigation.selectedItems = [review] }
                    fromReview.add(await time { app.hub.navigation.selectedItems = [project] })
                }
            }
        }
        var control = Samples()
        for _ in 0..<10 { control.add(await time {}) }
        control.report("no change:")
        fromProject.report("project after project:")
        fromReview.report("project after review:")
        window.orderOut(nil)
        return true
    }

    /// The main window and the Dock badge, before and after a day's worth of settings changes: a trial edited, the
    /// minute's refresh, and the filter changed. The last line says what the sidebar shows, to compare two builds.
    private static func benchSidebar(_ app: DebugApp) async {
        await app.loadProjectState()
        app.store.replyStore.start()
        let window = DebugSnapshot.window(app.mainWindow(MainWindowState()))
        let badge = DockBadge(hub: app.hub)
        badge.start()
        await app.hub.refresh()
        try? await Task.sleep(for: .seconds(3))
        print("\(app.store.localTrials.count) trials, \(app.store.remotePRs.count) PRs, \(app.store.projects.count) projects")
        let original = app.store.localTrials
        for settingsChanges in [0, 100] {
            for _ in 0..<settingsChanges {
                NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            }
            var count = Samples(), edit = Samples(), refresh = Samples(), filter = Samples()
            for round in 0..<DebugEnvironment.rounds {
                count.add(await time { _ = app.hub.badgeCount(inbox: .unread, rows: .needsMeNow) })
                edit.add(await time { app.store.localTrials[0].body += "\(round)" })
                refresh.add(await time { Task { await app.hub.refresh() } })
                filter.add(await time { UserDefaults.standard.set("notReviewed", forKey: SidebarFilter.storageKey) })
                _ = await time { UserDefaults.standard.removeObject(forKey: SidebarFilter.storageKey) }
            }
            print("after \(settingsChanges) settings changes")
            count.report("  badge count:")
            edit.report("  trial edited:")
            refresh.report("  refresh:")
            filter.report("  filter changed:")
            fflush(stdout)
        }
        app.store.localTrials = original
        _ = await time {}
        if let split = splitView(in: window.contentView) {
            var resize = Samples()
            for step in 0..<20 { resize.add(await time { split.setPosition(CGFloat(step % 2 == 0 ? 330 : 300), ofDividerAt: 0) }) }
            resize.report("  sidebar resized:")
        }
        let sidebar = app.store.sidebar
        let statuses = (sidebar.groups.flatMap(\.items) + sidebar.loose).map { "\($0.target.storageKey) \(app.hub.status(for: $0.target))" }
        var digest: UInt64 = 5381
        for byte in (statuses + app.hub.navigation.sidebarOrder.map(\.storageKey)).joined(separator: "\n").utf8 { digest = digest &* 33 &+ UInt64(byte) }
        print("fingerprint: \(digest), badge \(app.hub.badgeCount(inbox: .all, rows: .needsMe)), \(app.hub.navigation.sidebarOrder.count) rows")
        window.orderOut(nil)
    }

    private static func splitView(in view: NSView?) -> NSSplitView? {
        (view as? NSSplitView) ?? view?.subviews.lazy.compactMap { splitView(in: $0) }.first
    }

    /// Works down the inbox in the real window scene: with ⇧⌘D through the menu bar, 120 ms apart, then marking threads
    /// done one at a time and timing each. `gh` commands are only printed; the done marks need an LGTM_HOME copy.
    private static func benchInboxDone(_ app: DebugApp) async {
        guard DebugEnvironment.usesCopy else { return print("bench:inbox-done needs LGTM_HOME, to keep the real done marks untouched") }
        GitHubWrites.dryRun = true
        async let trials = TrialStore.loadLiveTrials()
        async let pullRequests = GitHubClient.fetchOpenPRs()
        await app.inbox.refresh()
        app.store.localTrials = await trials
        app.store.remotePRs = (try? await pullRequests) ?? []
        app.projects.reload()
        app.store.replyStore.start()
        app.inbox.simulate(unread: Set(app.store.inboxList.map(\.id)), done: [])
        MainWindowOpener.action?(id: MainWindow.id)
        try? await Task.sleep(for: .seconds(1))
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix(MainWindow.id) == true }?.setFrameOrigin(NSPoint(x: -4000, y: 0))
        app.hub.navigation.openInbox(app.store.inboxList.first?.id ?? "")
        print("\(app.store.inboxList.count) threads listed, \(app.store.sidebar.loose.count) loose PRs")
        guard app.store.inboxList.count > 2 else { return print("not enough threads: \(app.inbox.lastError ?? "remove inbox_done rows from the copy")") }
        fflush(stdout)
        try? await Task.sleep(for: .seconds(DebugEnvironment.wait ?? 15))
        var beeps = 0, missed = 0
        let presses = min(DebugEnvironment.rounds, app.store.inboxList.count / 2)
        for _ in 0..<presses {
            let before = app.store.inbox.count
            if !pressDone() { beeps += 1; describeDoneItems() } else if app.store.inbox.count == before { missed += 1 }
            try? await Task.sleep(for: .milliseconds(120))
        }
        print("done in a row: \(beeps) beeps and \(missed) presses without effect of \(presses)")
        fflush(stdout)
        try? await Task.sleep(for: .seconds(2))
        var samples = Samples()
        for _ in 0..<min(DebugEnvironment.rounds, app.store.inboxList.count - 1) {
            let selected = app.store.inboxItems(app.hub.navigation.selectedInboxIDs)
            samples.add(await time { app.inbox.markDone(selected) })
            try? await Task.sleep(for: .milliseconds(500))
        }
        samples.report("done:")
    }

    /// Sends ⇧⌘D to the main menu as AppKit does; false is what makes it beep.
    private static func pressDone() -> Bool {
        let key = CGEvent(keyboardEventSource: nil, virtualKey: 2, keyDown: true)
        key?.flags = [.maskCommand, .maskShift]
        guard let event = key.flatMap(NSEvent.init(cgEvent:)) else { return false }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }

    /// The items ⇧⌘D could have reached, after a beep.
    private static func describeDoneItems() {
        for item in (NSApp.mainMenu?.items ?? []).compactMap(\.submenu).flatMap(\.items) where item.title.contains("Done") {
            print("  \(item.menu?.title ?? "") › \(item.title): key “\(item.keyEquivalent)” \(item.keyEquivalentModifierMask.rawValue >> 17), enabled \(item.isEnabled)")
        }
    }

    /// Wall time to the first update pass and until idle, and the main thread's CPU time over each.
    private struct Timing {
        var firstPass = 0.0
        var settled = 0.0
        var firstPassCPU = 0.0
        var cpu = 0.0
    }

    private struct Samples {
        var timings: [Timing] = []

        mutating func add(_ timing: Timing) {
            timings.append(timing)
        }

        func report(_ label: String) {
            print("\(label) first pass wall \(summary(timings.map(\.firstPass)))")
            print("\(label) first pass cpu  \(summary(timings.map(\.firstPassCPU)))")
            print("\(label) until idle wall \(summary(timings.map(\.settled)))")
            print("\(label) until idle cpu  \(summary(timings.map(\.cpu)))")
        }
    }

    /// The first gap is the update pass that runs before the run loop sleeps; idle is the last gap over 4 ms
    /// before 150 ms of quiet, given up on after 5 s.
    private static func time(_ change: () -> Void) async -> Timing {
        let start = ContinuousClock.now
        let startCPU = threadCPU()
        change()
        var timing = Timing()
        var last = start
        var busyUntil = start
        var busyCPU = startCPU
        var first = true
        while last - busyUntil < .milliseconds(150), last - start < .seconds(5) {
            try? await Task.sleep(for: .milliseconds(1))
            let now = ContinuousClock.now
            let cpu = threadCPU()
            if first {
                timing.firstPass = milliseconds(now - start)
                timing.firstPassCPU = cpu - startCPU
                first = false
            }
            if now - last > .milliseconds(4) {
                busyUntil = now
                busyCPU = cpu
            }
            last = now
        }
        timing.settled = milliseconds(busyUntil - start)
        timing.cpu = busyCPU - startCPU
        return timing
    }

    /// The calling (main) thread's CPU time in milliseconds.
    private static func threadCPU() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    nonisolated private static func summary(_ values: [Double]) -> String {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return "no samples" }
        let median = sorted[sorted.count / 2]
        let mean = sorted.reduce(0, +) / Double(sorted.count)
        return String(format: "median %.1f ms, mean %.1f ms, max %.1f ms (n=%d)", median, mean, sorted.last!, sorted.count)
    }
}
