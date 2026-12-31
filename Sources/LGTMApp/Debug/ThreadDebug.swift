import AppKit
import Foundation
import SwiftUI

/// `snapshot:thread:<target>[,<target>]`: the thread panel on each review, signing in to T3 first if needed, and how
/// long T3 takes to show the first thread and then the next. Needs LGTM_HOME.
@MainActor
enum ThreadDebug {
    static func run(_ command: String, app: DebugApp) async -> Bool {
        let prefix = "snapshot:thread:"
        guard command.hasPrefix(prefix) else { return false }
        guard DebugEnvironment.usesCopy else {
            print("snapshot:thread needs LGTM_HOME")
            return true
        }
        let targets = command.dropFirst(prefix.count).split(separator: ",").compactMap { DebugCommands.parseTarget(String($0)) }
        do {
            try await snapshot(targets, app: app)
        } catch {
            print("error: \(error)")
        }
        return true
    }

    private static func snapshot(_ targets: [ReviewTarget], app: DebugApp) async throws {
        GitHubWrites.dryRun = true
        app.store.localTrials = TrialStore.loadRecords()
        let state = MainWindowState()
        state.showsThread = true
        let page = state.threadPage
        // WebKit stops laying out a page in a window nobody can see, which leaves T3's messages blank.
        let occlusion = Selector(("_setWindowOcclusionDetectionEnabled:"))
        if page.webView.responds(to: occlusion) { page.webView.perform(occlusion, with: nil) }
        let size = NSSize(width: DebugEnvironment.width, height: DebugEnvironment.height)
        let window = DebugSnapshot.window(app.mainWindow(state), size: size)
        for (index, target) in targets.enumerated() {
            let model = app.hub.model(for: target)
            await model.load()
            guard let threadId = model.deliveryThreadId else {
                print("\(target.storageKey): no thread")
                app.hub.navigation.selection = target
                try await DebugSnapshot.capture(window, name: "thread-\(index)")
                continue
            }
            let start = Date.now
            app.hub.navigation.selection = target
            try await DebugSnapshot.wait(seconds: 15) { page.threadId == threadId && page.phase != .checking }
            if page.phase == .signedOut {
                try await DebugSnapshot.capture(window, name: "thread-signed-out")
                await page.signIn()
            }
            try await waitForThread(threadId, on: page)
            print("\(target.storageKey): \(threadId) \(page.phase) after \(DebugSnapshot.seconds(since: start)), "
                + "width \(Int(page.webView.bounds.width))")
            let probe = "document.visibilityState + ', text ' + document.body.innerText.length + ', rows ' + document.querySelectorAll('[data-message-id],[data-index]').length"
            print("  \((try? await page.webView.evaluateJavaScript(probe)) ?? "-")")
            let buttons = "[...document.querySelectorAll('header button, button:has(> .lucide-panel-bottom)')].map(b => (b.ariaLabel || b.innerText) + (b.offsetWidth ? '' : ' (hidden)')).join(' | ')"
            print("  \((try? await page.webView.evaluateJavaScript(buttons)) ?? "-")")
            try await DebugSnapshot.capture(window, name: "thread-\(index)")
        }
        try await timeAppearance(window, page: page)
        try await togglePanels(state, page: page)
        window.orderOut(nil)
        if let target = targets.first { try await snapshotAlone(app.hub.model(for: target), page: page) }
    }

    /// How long T3's page takes to follow the window between light and dark.
    private static func timeAppearance(_ window: NSWindow, page: T3ThreadPage) async throws {
        let isDark = "document.documentElement.classList.contains('dark')"
        for name in [NSAppearance.Name.aqua, .darkAqua, .aqua, .darkAqua] {
            window.appearance = NSAppearance(named: name)
            let start = Date.now
            while Date.now.timeIntervalSince(start) < 5 {
                if try await page.webView.evaluateJavaScript(isDark) as? Bool == (name == .darkAqua) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            print("\(name.rawValue): followed after \(DebugSnapshot.seconds(since: start))")
        }
    }

    /// Opens and closes each panel beside the other, which AppKit's split view has crashed on.
    private static func togglePanels(_ state: MainWindowState, page: T3ThreadPage) async throws {
        for _ in 0..<10 {
            state.toggleThread()
            try await Task.sleep(for: .milliseconds(120))
            state.showsInspector.toggle()
            try await Task.sleep(for: .milliseconds(120))
        }
        print("toggled both 10 times, shows thread: \(state.showsThread), width \(Int(page.webView.bounds.width))")
    }

    /// The panel by itself, whose native controls the main window's offscreen drawing leaves out: signed in, then not.
    private static func snapshotAlone(_ model: ReviewModel, page: T3ThreadPage) async throws {
        for (name, page) in [("thread-alone", page), ("thread-sign-in", T3ThreadPage(dataStore: .nonPersistent()))] {
            let window = DebugSnapshot.window(
                ThreadPanel(model: model, page: page, picked: page.threadId, showOwn: {}, sendReview: {}), size: NSSize(width: 400, height: 760))
            try await Task.sleep(for: .seconds(2))
            print("\(name): \(page.phase)")
            try await DebugSnapshot.capture(window, name: name)
            window.orderOut(nil)
        }
    }

    /// T3's page is on the thread and its text has stopped changing.
    private static func waitForThread(_ threadId: String, on page: T3ThreadPage) async throws {
        var last = ""
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(250))
            if case .failed = page.phase { return }
            let text = try? await page.webView.evaluateJavaScript("location.pathname + ' ' + document.body.innerText.length") as? String
            if let text, text == last, text.contains(threadId.suffix(12)), !text.hasSuffix(" 0") { return }
            last = text ?? ""
        }
        print("gave up waiting, page at \(last)")
    }
}
