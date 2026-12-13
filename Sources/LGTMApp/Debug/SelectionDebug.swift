import AppKit
import SwiftUI

/// `bench:selection`: the main window offscreen, then each project and the first reviews selected in turn, timing how
/// long the main thread stays busy before the sidebar and detail show the new selection.
@MainActor
enum SelectionDebug {
    static func run(_ command: String, app: DebugApp) async -> Bool {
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
                for project in projects { fromProject.add(await time { app.hub.selectedItems = [project] }) }
            }
            if mode != "project" {
                for (project, review) in zip(projects, reviews) {
                    _ = await time { app.hub.selectedItems = [review] }
                    fromReview.add(await time { app.hub.selectedItems = [project] })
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

    /// The first gap is the update pass that runs before the run loop sleeps; idle is the last gap over 4 ms before 150 ms of quiet.
    private static func time(_ change: () -> Void) async -> Timing {
        let start = ContinuousClock.now
        let startCPU = threadCPU()
        change()
        var timing = Timing()
        var last = start
        var busyUntil = start
        var busyCPU = startCPU
        var first = true
        while last - busyUntil < .milliseconds(150) {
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
