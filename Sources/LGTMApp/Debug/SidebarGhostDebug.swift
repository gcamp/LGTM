import AppKit
import SwiftUI

/// `sidebar-ghosts`: made-up reviews in the sidebar offscreen, put through merges, snoozes, filters and clicks in random
/// order, looking after each for a row the List removed but left drawn over the others. LGTM_HOME must be an empty folder.
@MainActor
enum SidebarGhostDebug {
    static func run(_ command: String, app: DebugApp) async -> Bool {
        guard command == "sidebar-ghosts" else { return false }
        guard DebugEnvironment.usesCopy else {
            print("sidebar-ghosts needs LGTM_HOME, to keep the real database untouched")
            return true
        }
        let first = DebugEnvironment.seed
        for seed in first..<first + max(1, DebugEnvironment.rounds) { await Walk(seed: UInt64(seed), app: app).run() }
        return true
    }

    /// The sidebar as the main window holds it, without the reviews, which take most of a step's time.
    private struct SidebarAlone: View {
        @Bindable var hub: ReviewHub

        var body: some View {
            NavigationSplitView {
                Sidebar(selection: $hub.selectedItems, window: MainWindowState()).navigationSplitViewColumnWidth(290)
            } detail: {
                Color.clear
            }
            .onChange(of: hub.targets) { hub.reviewsChanged() }
        }
    }

    @MainActor
    private final class Walk {
        let seed: UInt64
        let app: DebugApp
        var random: SeededRandom
        var log: [String] = []

        /// What clicks change in the sidebar and a walk must not inherit from the last one.
        private static let settings = [
            SidebarFilter.storageKey, "collapsedProjects", "collapsedGroups", "expandedWaitingTails", "collapsedSidebarSections",
        ]

        init(seed: UInt64, app: DebugApp) {
            self.seed = seed
            self.app = app
            random = SeededRandom(state: seed)
        }

        func run() async {
            for key in Self.settings { UserDefaults.standard.removeObject(forKey: key) }
            fill()
            app.hub.selectedItems = []
            let window = DebugSnapshot.window(SidebarAlone(hub: app.hub).withStores(app), size: NSSize(width: 700, height: 920))
            defer { window.orderOut(nil) }
            try? await Task.sleep(for: .seconds(1))
            guard let table = Self.table(in: window.contentView) else { return print("no sidebar table") }
            for _ in 0..<40 {
                step(table)
                try? await Task.sleep(for: .milliseconds(200))
                guard Self.ghosts(in: table).isEmpty else {
                    try? await Task.sleep(for: .milliseconds(1500))
                    let ghosts = Self.ghosts(in: table)
                    guard !ghosts.isEmpty else { continue }
                    print("seed \(seed): \(ghosts.count) ghost(s) after \(log.count) steps: \(log.suffix(6).joined(separator: " → "))")
                    for ghost in ghosts { print("  \(ghost.frame) selected \(ghost.isSelected)") }
                    fflush(stdout)
                    return
                }
            }
            print("seed \(seed): no ghost in \(log.count) steps, \(table.numberOfRows) rows")
            fflush(stdout)
        }

        /// Three projects, each with a PR, a trial stacked on it in a group with it, and a few trials alone.
        private func fill() {
            let now = Date.now
            var trials: [LocalTrial] = [], prs: [RemotePR] = [], groups: [ReviewGroup] = [], projects: [Project] = []
            var snoozes: [String: SnoozeRecord] = [:]
            for p in 1...3 {
                let pr = RemotePR(
                    repo: "O/R", number: p, title: "PR \(p) that the grouped trial is stacked on", url: URL(string: "https://example.com/\(p)")!,
                    headRef: "b\(p)", isDraft: false, section: p == 1 ? .readyToMerge : .awaitingReview, updatedAt: now)
                prs.append(pr)
                let ids = (0..<4).map { "p\(p)-t\($0)" }
                for id in ids {
                    trials.append(LocalTrial(
                        id: id, repoPath: "/nowhere", worktreePath: "/nowhere", branch: "b-\(id)", baseRef: "origin/main",
                        title: "Trial \(id) with a title long enough to wrap on two lines", body: "", createdAt: now,
                        priority: id.hasSuffix("0") ? .critical : .high))
                }
                snoozes[ids[0]] = SnoozeRecord(wake: .merged([pr.ref]), note: nil, at: now)
                groups.append(ReviewGroup(name: "Group \(p)", members: [pr.id, ids[0]]))
                projects.append(Project(id: "p\(p)", name: "Project \(p)", createdAt: now, trialIds: ids, pullRequests: [pr.id]))
            }
            app.store.snoozes = snoozes
            app.store.savedGroups = groups
            app.store.projects = projects
            app.store.localTrials = trials
            app.store.remotePRs = prs
        }

        private func step(_ table: NSTableView) {
            let store = app.store
            switch Int.random(in: 0..<10, using: &random) {
            case 0...3:
                let row = Int.random(in: 0..<max(1, table.numberOfRows), using: &random)
                log.append("click row \(row)")
                Self.click(row, in: table)
            case 4, 5:
                let preset = FilterPreset.allCases.randomElement(using: &random)!
                log.append("filter \(preset.title)")
                UserDefaults.standard.set(preset.filter.rawValue, forKey: SidebarFilter.storageKey)
            case 6:
                guard let pr = store.remotePRs.randomElement(using: &random) else { return }
                log.append("select and merge \(pr.id)")
                app.hub.selection = pr.target
                store.noteMerged(pr.id)
            case 7:
                guard let pr = store.remotePRs.first(where: { $0.target == app.hub.selection }) else { return }
                log.append("merge the selected \(pr.id)")
                store.noteMerged(pr.id)
            case 8:
                let keys = store.snoozes.filter(\.value.isActive).keys.sorted()
                guard let key = keys.randomElement(using: &random) else { return }
                log.append("wake \(key)")
                store.snoozes[key]?.wokeAt = .now
            default:
                guard let target = app.hub.selection else { return }
                log.append("snooze the selected \(target.snoozeKey)")
                store.snoozes[target.snoozeKey] = SnoozeRecord(wake: .until(.distantFuture), note: nil, at: .now)
            }
        }

        private static func click(_ row: Int, in table: NSTableView) {
            guard let window = table.window, row < table.numberOfRows else { return }
            table.scrollRowToVisible(row)
            let rect = table.rect(ofRow: row)
            let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            }
            guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return }
            NSApp.postEvent(up, atStart: true)
            window.sendEvent(down)
        }

        /// The sidebar's table, the first in the window.
        private static func table(in view: NSView?) -> NSTableView? {
            guard let view else { return nil }
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { Self.table(in: $0) }.first
        }

        /// Row views on screen that belong to none of the table's rows and cover one that does.
        private static func ghosts(in table: NSTableView) -> [NSTableRowView] {
            let rows = table.subviews.compactMap { $0 as? NSTableRowView }.filter { !$0.isHidden && $0.alphaValue > 0 }
            let live = rows.filter { table.row(for: $0) >= 0 }
            return rows.filter { row in
                table.row(for: row) < 0 && row.frame.intersects(table.visibleRect) && live.contains { $0.frame.intersects(row.frame) }
            }
        }
    }

    /// SplitMix64, so a seed replays the same walk.
    private struct SeededRandom: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
