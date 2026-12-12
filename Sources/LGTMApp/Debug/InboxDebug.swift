import AppKit
import SwiftUI

/// `inbox`, `snapshot:inbox` and `inbox-shelf`. Read and done only print their `gh` commands.
@MainActor
enum InboxDebug {
    static func run(_ command: String, app: DebugApp) async -> Bool {
        switch command {
        case "inbox": await printInbox(app)
        case "snapshot:inbox": await snapshot(app)
        case "inbox-shelf": await dumpShelf(app)
        default: return false
        }
        return true
    }

    /// The mapped inbox, a second poll, then the `gh` commands read and done would run.
    private static func printInbox(_ app: DebugApp) async {
        let inbox = app.inbox
        let store = app.store
        inbox.dryRun = true
        let start = Date.now
        await inbox.refresh()
        if let error = inbox.lastError { return print("error: \(error)") }
        print("\(store.inbox.count) listed, \(store.unreadInbox.count) unread, in \(DebugSnapshot.seconds(since: start))")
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
        print("second poll: \(inbox.lastPollChanged ? "changed" : "not modified (304)"), \(store.inbox.count) items in \(DebugSnapshot.seconds(since: before))")
        guard let first = store.inbox.first else { return }
        await inbox.markRead([first]).value
        print("after mark read: \(first.id) unread=\(inbox.item(first.id)?.unread.description ?? "gone")")
        await inbox.markDone([first]).value
        print("after mark done: \(first.id) \(inbox.item(first.id) == nil ? "removed" : "still listed"), \(store.inbox.count) left")
        await inbox.markAllDone().value
        print("after mark all done: \(store.inbox.count) left")
    }

    /// The sidebar and popover with and without hover controls, then the second thread opened in the window and dropped
    /// as if done on github.com. With fewer than two unread threads, every third one is shown unread.
    private static func snapshot(_ app: DebugApp) async {
        let store = app.store
        let inbox = app.inbox
        inbox.dryRun = true
        do {
            await app.loadProjectState()
            print("\(store.inbox.count) in the inbox, \(store.unreadInbox.count) unread, \(store.remotePRs.count) PRs")
            app.hub.selectedItems = []
            if store.unreadInbox.count < 2 {
                inbox.simulate(unread: Set(store.inbox.enumerated().filter { $0.offset % 3 == 0 }.map(\.element.id)), done: [])
            }
            let mainWindow = app.mainWindow(MainWindowState())
            compare(try await render(mainWindow, hovered: false), try await render(mainWindow, hovered: true), name: "sidebar")
            let menu = app.menu()
            let menuSize = NSSize(width: 380, height: 700)
            compare(
                try await render(menu, size: menuSize, hovered: false), try await render(menu, size: menuSize, hovered: true),
                name: "popover")

            let state = MainWindowState()
            let window = DebugSnapshot.window(app.mainWindow(state))
            try await Task.sleep(for: .seconds(1.5))
            try await DebugSnapshot.capture(window, name: "inbox", webView: state.page.webView)
            guard store.inbox.count >= 2 else { return print("fewer than two threads, none to open") }
            let opened = store.inbox[1]
            app.hub.openInbox(opened.id)
            print("opening \(inbox.pageURL(for: opened))")
            try await Task.sleep(for: .seconds(1))
            try await DebugSnapshot.wait(seconds: 20) { !state.inboxBrowser.isLoading }
            try await Task.sleep(for: .seconds(2))
            print("pane shows \(state.inboxBrowser.currentURL?.absoluteString ?? "nothing")")
            try await DebugSnapshot.capture(window, name: "inbox-pane", webView: state.inboxBrowser.webView)
            inbox.simulate(unread: [], done: [opened.id])
            try await Task.sleep(for: .seconds(1))
            print("after done on GitHub: \(inbox.item(opened.id).map { "kept, doneOnGitHub=\($0.doneOnGitHub)" } ?? "removed")")
            try await DebugSnapshot.capture(window, name: "inbox-gone", webView: state.inboxBrowser.webView)
        } catch {
            print("error: \(error)")
        }
    }

    /// Hover state is read when a row is built, so each state gets its own window.
    private static func render(
        _ root: some View, size: NSSize = NSSize(width: 1500, height: 920), hovered: Bool
    ) async throws -> NSBitmapImageRep {
        DebugUI.forcesHover = hovered
        defer { DebugUI.forcesHover = false }
        let window = DebugSnapshot.window(root, size: size)
        window.appearance = NSAppearance(named: .aqua)
        try await Task.sleep(for: .seconds(1.5))
        guard let bitmap = try await DebugSnapshot.bitmap(of: window, webView: nil) else { throw DebugError.failed("no bitmap") }
        window.orderOut(nil)
        return bitmap
    }

    /// Writes both renders and prints where they differ by more than the hover tint, in points.
    private static func compare(_ plain: NSBitmapImageRep, _ hovered: NSBitmapImageRep, name: String) {
        try? DebugSnapshot.write(plain, to: DebugSnapshot.path("\(name)-plain"))
        try? DebugSnapshot.write(hovered, to: DebugSnapshot.path("\(name)-hovered"))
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

    /// Loads an already-read PR thread with its notification bar, prints the bar's forms, then presses Done with every
    /// request to GitHub blocked. Run it from a copy of LGTM.app so the web view is signed in.
    private static func dumpShelf(_ app: DebugApp) async {
        let inbox = app.inbox
        inbox.dryRun = true
        await inbox.refresh()
        guard let item = app.store.inbox.first(where: { !$0.unread && $0.kind == .pullRequest }) else { return print("no read PR thread") }
        let browser = GitHubBrowser()
        let window = DebugSnapshot.window(Color.clear)
        window.contentView = browser.webView
        browser.show(inbox.pageURL(for: item), threadId: item.id)
        print("loading \(inbox.pageURL(for: item))")
        try? await Task.sleep(for: .seconds(1))
        try? await DebugSnapshot.wait(seconds: 20) { !browser.isLoading }
        try? await Task.sleep(for: .seconds(3))
        let dump = try? await browser.webView.callAsyncJavaScript(shelfForms, contentWorld: .page)
        print(dump as? String ?? "nothing")
        var caught: [InboxItem.ID] = []
        browser.onDone = { id in
            caught.append(id)
            inbox.doneOnPage(id)
        }
        let clicked = try? await browser.webView.callAsyncJavaScript(pressDone, contentWorld: .page)
        try? await Task.sleep(for: .seconds(1))
        let leak = try? await browser.webView.callAsyncJavaScript("return window.lgtmDebugLeak || 'none'", contentWorld: .page)
        print("clicked: \(clicked as? String ?? "-"), caught: \(caught), expected \(item.id), leaked to GitHub: \(leak as? String ?? "-")")
        print("after Done on the page: \(inbox.item(item.id) == nil ? "removed" : "still listed")")
    }

    private static let shelfForms = """
        const forms = [...document.querySelectorAll('form')].filter((f) => /notification/.test(f.getAttribute('action') || ''));
        const shelf = [...document.querySelectorAll('[class*="notification-shelf"], notification-shelf-watcher')];
        return forms.map((f) => f.outerHTML).join('\\n----\\n') + '\\n==== shelf ====\\n' + shelf.map((e) => e.outerHTML.slice(0, 6000)).join('\\n----\\n');
        """

    /// Blocks anything reaching GitHub's own handlers or /notifications, then presses the visible Done button.
    private static let pressDone = """
        function block(event) {
          event.preventDefault();
          event.stopImmediatePropagation();
          window.lgtmDebugLeak = 'submit ' + event.target.getAttribute('action');
        }
        window.addEventListener('submit', block, true);
        document.addEventListener('submit', block, true);
        const originalFetch = window.fetch;
        window.fetch = function (input) {
          const url = input instanceof Request ? input.url : String(input);
          if (url.includes('/notifications/')) {
            window.lgtmDebugLeak = 'fetch ' + url;
            return Promise.reject(new Error('blocked'));
          }
          return originalFetch.apply(this, arguments);
        };
        const originalOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, url) {
          if (String(url).includes('/notifications/')) {
            window.lgtmDebugLeak = 'xhr ' + url;
            throw new Error('blocked');
          }
          return originalOpen.apply(this, arguments);
        };
        const form = [...document.querySelectorAll('form')]
          .find((f) => (f.getAttribute('action') || '').startsWith('/notifications/beta/archive') && f.offsetParent !== null);
        if (!form) return 'no visible Done form';
        form.querySelector('button[type=submit]').click();
        return form.getAttribute('action');
        """
}
