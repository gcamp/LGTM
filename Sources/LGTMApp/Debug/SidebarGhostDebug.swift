import AppKit
import SwiftUI

/// `sidebar-ghosts`: made-up reviews in the sidebar offscreen, put through merges, snoozes, filters and clicks in random
/// order, looking after each for rows drawn out of place, left over or missing. LGTM_HOME must be an empty folder.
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
        let hub: ReviewHub

        var body: some View {
            @Bindable var navigation = hub.navigation
            NavigationSplitView {
                Sidebar(selection: $navigation.selectedItems, window: MainWindowState()).navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 400)
            } detail: {
                Color.clear
            }
            .onChange(of: hub.navigation.targets) { hub.reviewsChanged() }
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
            app.hub.navigation.selectedItems = []
            let window = DebugSnapshot.window(
                SidebarAlone(hub: app.hub).withStores(app), size: NSSize(width: 700, height: 920), type: DebugSnapshot.KeyWindow.self)
            defer { window.orderOut(nil) }
            try? await Task.sleep(for: .seconds(1))
            guard let table = Self.table(in: window.contentView) else { return print("no sidebar table") }
            for _ in 0..<80 {
                step(table)
                // Often shorter than an animation, so the next step lands in the middle of it.
                try? await Task.sleep(for: .milliseconds(Int.random(in: 10...300, using: &random)))
                guard !problems(in: table).isEmpty else { continue }
                try? await Task.sleep(for: .milliseconds(1200))
                let problems = problems(in: table)
                guard !problems.isEmpty else { continue }
                print("seed \(seed): after \(log.count) steps: \(log.suffix(6).joined(separator: " → "))")
                for problem in problems { print("  \(problem)") }
                fflush(stdout)
                return
            }
            print("seed \(seed): fine after \(log.count) steps, \(table.numberOfRows) rows, \(Int(table.frame.width)) pt wide")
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
            switch Int.random(in: 0..<18, using: &random) {
            case 16:
                let width = CGFloat(Int.random(in: 240...400, using: &random))
                log.append("resize to \(width)")
                Self.splitView(around: table)?.setPosition(width, ofDividerAt: 0)
            case 17:
                let y = CGFloat.random(in: -98...max(0, table.frame.height), using: &random)
                log.append("scroll to \(Int(y))")
                table.scrollToVisible(NSRect(x: 0, y: y, width: 1, height: 600))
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
                app.hub.navigation.selection = pr.target
                store.noteMerged(pr.id)
            case 7:
                guard let pr = store.remotePRs.first(where: { $0.target == app.hub.navigation.selection }) else { return }
                log.append("merge the selected \(pr.id)")
                store.noteMerged(pr.id)
            case 8:
                let keys = store.snoozes.filter(\.value.isActive).keys.sorted()
                guard let key = keys.randomElement(using: &random) else { return }
                log.append("wake \(key)")
                store.snoozes[key]?.wokeAt = .now
            case 9, 10:
                let project = "p\(Int.random(in: 1...3, using: &random))"
                let collapsed = UserDefaults.standard.string(forKey: "collapsedProjects") ?? ""
                log.append("fold or unfold \(project)")
                UserDefaults.standard.set(collapsed == project ? "" : project, forKey: "collapsedProjects")
            case 11:
                let section = Bool.random(using: &random) ? "projects" : ""
                log.append("collapsed section: \(section)")
                UserDefaults.standard.set(section, forKey: "collapsedSidebarSections")
            case 12:
                let key = [123, 124, 125, 126].randomElement(using: &random)!
                log.append("arrow key \(key)")
                Self.press(UInt16(key), in: table)
            case 13:
                guard let trial = store.localTrials.randomElement(using: &random) else { return }
                let project = Int.random(in: 0...3, using: &random)
                log.append("move \(trial.id) to project \(project)")
                for index in store.projects.indices {
                    store.projects[index].trialIds.removeAll { $0 == trial.id }
                    if index + 1 == project { store.projects[index].trialIds.append(trial.id) }
                }
            case 14:
                guard let group = store.savedGroups.indices.randomElement(using: &random) else { return }
                log.append("ungroup \(group)")
                store.savedGroups.remove(at: group)
            default:
                guard let target = app.hub.navigation.selection else { return }
                log.append("snooze the selected \(target.snoozeKey)")
                store.snoozes[target.snoozeKey] = SnoozeRecord(wake: .until(.distantFuture), note: nil, at: .now)
            }
        }

        private static func press(_ key: UInt16, in table: NSTableView) {
            let character = [123: NSEvent.SpecialKey.leftArrow, 124: .rightArrow, 125: .downArrow, 126: .upArrow][Int(key)]!
            let text = String(Character(character.unicodeScalar))
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: table.window?.windowNumber ?? 0, context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: key)
            else { return }
            table.keyDown(with: event)
        }

        /// What the table shows wrong: ghosts, rows out of place, rows other than the sidebar's, or another selection.
        private func problems(in table: NSTableView) -> [String] {
            var problems = Self.ghosts(in: table).map { "ghost at \($0.frame), selected \($0.isSelected)" }
            table.enumerateAvailableRowViews { view, row in
                let rect = table.rect(ofRow: row)
                if abs(view.frame.minY - rect.minY) > 0.01 || abs(view.frame.height - rect.height) > 0.01 {
                    problems.append("row \(row) at \(view.frame), not \(rect)")
                }
            }
            // The visible rows must be there to be drawn, too.
            let visible = table.rows(in: table.visibleRect)
            for row in visible.lowerBound..<visible.upperBound where table.rowView(atRow: row, makeIfNecessary: false) == nil {
                problems.append("row \(row) has no view")
            }
            guard let coordinator = table.delegate as? SidebarTable.Coordinator else { return problems }
            if coordinator.rows != coordinator.table.rows { problems.append("rows not applied") }
            var top = 0.0
            for (index, row) in coordinator.rows.enumerated() where table.numberOfRows == coordinator.rows.count {
                let y = table.rect(ofRow: index).minY
                if abs(y - top) > 0.01 { problems.append("row \(index) starts at \(y), not \(top)") }
                top += coordinator.measure(row)
            }
            let shown = Set(coordinator.rows.compactMap(\.selection))
            let selected = Set(table.selectedRowIndexes.compactMap { coordinator.rows[$0].selection })
            if selected != app.hub.navigation.selectedItems.intersection(shown) { problems.append("selected \(selected), not \(app.hub.navigation.selectedItems)") }
            if table.numberOfRows != coordinator.rows.count { problems.append("\(table.numberOfRows) rows, not \(coordinator.rows.count)") }
            return problems
        }

        private static func click(_ row: Int, in table: NSTableView) {
            guard let window = table.window, row < table.numberOfRows else { return }
            table.scrollRowToVisible(row)
            let rect = table.rect(ofRow: row)
            let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            (window as? DebugSnapshot.KeyWindow)?.click(point)
        }

        private static func splitView(around view: NSView) -> NSSplitView? {
            (view as? NSSplitView) ?? view.superview.flatMap { splitView(around: $0) }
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
