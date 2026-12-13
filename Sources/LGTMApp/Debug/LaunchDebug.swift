import AppKit
import Darwin

/// `launch`: starts the stores as the app does, opens the main window offscreen and prints, in ms since the process
/// started, when each source first arrives and every time the sidebar's rows change. LGTM_DEBUG_WAIT sets how long (20 s).
@MainActor
enum LaunchDebug {
    static func run(_ command: String, app: DebugApp) async -> Bool {
        guard command == "launch" else { return false }
        let start = processStart()
        let store = app.store
        app.poller.onRefreshed = { Task { await app.projects.refreshIndex() } }
        app.poller.start()
        app.inbox.start()
        app.trialStore.start()
        app.projects.start()
        store.replyStore.start()
        let window = DebugSnapshot.window(app.mainWindow(MainWindowState()))
        var arrived: Set<String> = []
        var lastPlacement = ""
        var worstStall: Duration = .zero
        var previous = ContinuousClock.now
        let end = ContinuousClock.now + .seconds(DebugEnvironment.wait ?? 20)
        while ContinuousClock.now < end {
            let sources = [
                ("projects", !store.projects.isEmpty), ("trials", !store.localTrials.isEmpty), ("prs", !store.remotePRs.isEmpty),
                ("inbox", !store.inbox.isEmpty), ("index", store.sessionIndex != SessionIndex()),
            ]
            for (name, ready) in sources where ready && arrived.insert(name).inserted {
                print("\(milliseconds(since: start)) \(name) arrived")
            }
            let sidebar = store.sidebar
            let placement = placement(of: sidebar)
            if placement != lastPlacement {
                print("\(milliseconds(since: start)) sidebar \(rowSummary(sidebar))")
                lastPlacement = placement
            }
            try? await Task.sleep(for: .milliseconds(10))
            let now = ContinuousClock.now
            worstStall = max(worstStall, now - previous - .milliseconds(10))
            previous = now
        }
        print(String(format: "worst main-thread stall: %.0f ms", worstStall / .milliseconds(1)))
        window.orderOut(nil)
        return true
    }

    /// Which project holds each row, so a regrouping with the same counts still shows.
    private static func placement(of sidebar: SidebarGrouping) -> String {
        let groups = sidebar.groups.map { "\($0.id): \($0.items.map(\.member.key).joined(separator: ","))" }
        return (groups + [sidebar.loose.map(\.member.key).joined(separator: ",")]).joined(separator: "\n")
    }

    private static func rowSummary(_ sidebar: SidebarGrouping) -> String {
        let grouped = sidebar.groups.map(\.items.count).reduce(0, +)
        return "\(grouped) rows in \(sidebar.groups.count) projects, \(sidebar.loose.count) loose"
    }

    private static func milliseconds(since start: Date) -> String {
        String(format: "%6.0f ms", Date.now.timeIntervalSince(start) * 1000)
    }

    private static func processStart() -> Date {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return .now }
        let time = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000)
    }
}
