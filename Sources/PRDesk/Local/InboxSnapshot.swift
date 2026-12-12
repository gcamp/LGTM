import AppKit
import SwiftUI

/// PRDESK_DEBUG=snapshot:inbox: the main window with the inbox, the sidebar and popover with and without every hover
/// control shown, and the first thread opened in the pane. Read and done only print their `gh` commands.
@MainActor
enum InboxSnapshot {
    static func run(
        store: AppStore, poller: PRPoller, inbox: InboxPoller, hub: ReviewHub, projects: ProjectStore,
        quickActions: QuickActionRunner
    ) async {
        inbox.dryRun = true
        do {
            await DebugCommands.loadProjectState(store: store, projects: projects, inbox: inbox)
            print("\(store.inbox.count) in the inbox, \(store.remotePRs.count) PRs")
            hub.selectedItems = []

            let plain = try await render(hovered: false) {
                mainWindow(MainWindowState(), store, poller, inbox, hub, projects, quickActions)
            }
            let hovered = try await render(hovered: true) {
                mainWindow(MainWindowState(), store, poller, inbox, hub, projects, quickActions)
            }
            compare(plain, hovered, name: "sidebar")
            let popoverPlain = try await render(hovered: false) { popover(store, poller, inbox, hub, projects, quickActions) }
            let popoverHovered = try await render(hovered: true) { popover(store, poller, inbox, hub, projects, quickActions) }
            compare(popoverPlain, popoverHovered, name: "popover")

            let state = MainWindowState()
            let window = mainWindow(state, store, poller, inbox, hub, projects, quickActions)
            try await Task.sleep(for: .seconds(1.5))
            try await DebugCommands.captureBoth(window, state: state, name: "inbox-")
            guard let first = store.inbox.first else { return print("inbox is empty, no thread to open") }
            hub.openInbox(first.id)
            print("opening \(inbox.pageURL(for: first))")
            let deadline = Date.now.addingTimeInterval(20)
            try await Task.sleep(for: .seconds(1))
            while state.inboxBrowser.isLoading && Date.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
            try await Task.sleep(for: .seconds(2))
            print("pane shows \(state.inboxBrowser.currentURL?.absoluteString ?? "nothing")")
            try await DebugCommands.captureBoth(window, state: state, name: "inbox-pane-", webView: state.inboxBrowser.webView)
        } catch {
            print("error: \(error)")
        }
    }

    private static func mainWindow(
        _ state: MainWindowState, _ store: AppStore, _ poller: PRPoller, _ inbox: InboxPoller, _ hub: ReviewHub,
        _ projects: ProjectStore, _ quickActions: QuickActionRunner
    ) -> NSWindow {
        DebugCommands.offscreenWindow(
            MainWindow(state: state).environment(store).environment(poller).environment(inbox).environment(hub)
                .environment(projects).environment(quickActions))
    }

    private static func popover(
        _ store: AppStore, _ poller: PRPoller, _ inbox: InboxPoller, _ hub: ReviewHub, _ projects: ProjectStore,
        _ quickActions: QuickActionRunner
    ) -> NSWindow {
        DebugCommands.offscreenWindow(
            MenuContentView().environment(store).environment(poller).environment(inbox).environment(hub)
                .environment(projects).environment(quickActions),
            size: NSSize(width: 380, height: 700))
    }

    /// Hover state is read when a row is built, so each state gets its own window.
    private static func render(hovered: Bool, window make: () -> NSWindow) async throws -> NSBitmapImageRep {
        DebugHover.forced = hovered
        defer { DebugHover.forced = false }
        let window = make()
        window.appearance = NSAppearance(named: .aqua)
        try await Task.sleep(for: .seconds(1.5))
        guard let bitmap = try await DebugCommands.bitmap(of: window, webView: nil) else { throw ReviewError.missingTrial("no bitmap") }
        window.orderOut(nil)
        return bitmap
    }

    /// Writes both renders and prints where they differ by more than the hover tint, in points.
    private static func compare(_ plain: NSBitmapImageRep, _ hovered: NSBitmapImageRep, name: String) {
        write(plain, "/tmp/prdesk-snapshot-\(name)-plain.png")
        write(hovered, "/tmp/prdesk-snapshot-\(name)-hovered.png")
        guard plain.pixelsWide == hovered.pixelsWide, plain.pixelsHigh == hovered.pixelsHigh,
              let a = plain.bitmapData, let b = hovered.bitmapData, plain.bytesPerRow == hovered.bytesPerRow
        else { return print("\(name): renders differ in size") }
        let samples = plain.samplesPerPixel
        let scale = Double(plain.pixelsWide) / plain.size.width
        var changed = 0
        var columns: [Int: Int] = [:]
        var minX = Int.max, maxX = -1, minY = Int.max, maxY = -1
        for y in 0..<plain.pixelsHigh {
            for x in 0..<plain.pixelsWide {
                let offset = y * plain.bytesPerRow + x * samples
                let differs = (0..<min(samples, 3)).contains { abs(Int(a[offset + $0]) - Int(b[offset + $0])) > 64 }
                guard differs else { continue }
                changed += 1
                columns[Int(Double(x) / scale) / 10 * 10, default: 0] += 1
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard changed > 0 else { return print("\(name): identical") }
        let box = [minX, minY, maxX, maxY].map { Int(Double($0) / scale) }
        print("\(name): \(changed) px changed, within x \(box[0])...\(box[2]) y \(box[1])...\(box[3]) of \(Int(plain.size.width))pt")
        print("  by 10pt column: \(columns.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "))")
    }

    private static func write(_ bitmap: NSBitmapImageRep, _ path: String) {
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
