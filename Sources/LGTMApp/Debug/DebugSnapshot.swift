import AppKit
import SwiftUI
import WebKit

/// The app's stores, handed to every debug command.
@MainActor
struct DebugApp {
    let store: AppStore
    let trialStore: TrialStore
    let poller: PRPoller
    let inbox: InboxPoller
    let hub: ReviewHub
    let projects: ProjectStore
    let quickActions: QuickActionRunner
    let actions: ReviewActions

    /// The main window's content with every store in its environment.
    func mainWindow(_ state: MainWindowState) -> some View {
        MainWindow(state: state).withStores(self)
    }

    func menu() -> some View {
        MenuContentView().withStores(self)
    }

    /// The Conversation and Changes views' inspectors side by side, at the width the window gives them by default.
    func inspectors(_ model: ReviewModel, page: DiffPage) -> some View {
        HStack(spacing: 0) {
            if model.pullRequestRef != nil {
                ConversationInspector(model: model).frame(width: 290)
                Divider()
            }
            FileInspector(model: model, page: page).frame(width: 290)
        }
        .withStores(self)
    }

    /// Real trials, PRs and projects, read-only unless LGTM_DEBUG_ACCEPT=1 on an LGTM_HOME copy.
    func loadProjectState() async {
        store.localTrials = await TrialStore.loadLiveTrials()
        await inbox.refresh()
        let fetched = (try? await GitHubClient.fetchOpenPRs()) ?? []
        store.remotePRs = HandledReviews.reconcile(fetched, records: HandledReviews.load()).prs
        store.hasReadPullRequests = true
        projects.reload()
        let start = Date.now
        await projects.refreshIndex()
        print("indexed transcripts in \(DebugSnapshot.seconds(since: start))")
        guard DebugEnvironment.acceptsSuggestions else { return }
        guard DebugEnvironment.usesCopy else { return print("LGTM_DEBUG_ACCEPT needs LGTM_HOME, to keep the real database untouched") }
        for suggestion in projects.suggestions {
            print("accepting “\(suggestion.name)” (\(suggestion.members.count) items)")
            _ = projects.accept(suggestion, name: suggestion.name)
        }
    }
}

extension View {
    func withStores(_ app: DebugApp) -> some View {
        environment(app.store).environment(app.poller).environment(app.inbox).environment(app.hub).environment(app.projects)
            .environment(app.quickActions).environment(app.actions)
    }
}

/// Offscreen windows and their PNGs, written to /tmp/lgtm-snapshot-<name>-<light|dark>.png.
@MainActor
enum DebugSnapshot {
    /// A window to capture, with the web view drawn into it since `cacheDisplay` leaves out-of-process content blank.
    struct Shot {
        var name: String
        var window: NSWindow
        var webView: WKWebView?
    }

    static func path(_ name: String) -> String {
        "/tmp/lgtm-snapshot-\(name).png"
    }

    /// Takes clicks as the window in front does, though the app stays in the background.
    final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }

        /// Presses and releases the mouse through the event queue. The first click only activates the window.
        func click(_ point: NSPoint, modifiers: NSEvent.ModifierFlags = [], count: Int = 1) {
            Self.pretendActive
            for click in 1...count {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: windowNumber, context: nil, eventNumber: 0, clickCount: click, pressure: 1)
                    if let event { NSApplication.shared.postEvent(event, atStart: false) }
                }
            }
        }

        private static let pretendActive: Void = {
            let isActive: @convention(block) (AnyObject) -> Bool = { _ in true }
            let getter = class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.isActive))
            if let getter { method_setImplementation(getter, imp_implementationWithBlock(isActive)) }
        }()
    }

    static func window(
        _ root: some View, size: NSSize = NSSize(width: 1500, height: 920), type: NSWindow.Type = NSWindow.self
    ) -> NSWindow {
        let hosting = NSHostingController(rootView: root)
        hosting.sceneBridgingOptions = .all
        let window = type.init(
            contentRect: NSRect(origin: NSPoint(x: -4000, y: 0), size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentViewController = hosting
        window.setContentSize(size)
        window.orderBack(nil)
        return window
    }

    /// The visible popover, which SwiftUI shows in a window of its own.
    static func popover() -> NSWindow? {
        NSApp.windows.first { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }
    }

    static func capture(_ window: NSWindow, name: String, webView: WKWebView? = nil) async throws {
        try await capture([Shot(name: name, window: window, webView: webView)])
    }

    /// Renders every shot in the light appearance, then the dark one.
    static func capture(_ shots: [Shot], settle: Duration = .milliseconds(800)) async throws {
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for shot in shots { shot.window.appearance = NSAppearance(named: appearance) }
            try await Task.sleep(for: settle)
            for shot in shots {
                try await write(bitmap(of: shot.window, webView: shot.webView), to: path("\(shot.name)-\(appearanceName)"))
            }
        }
        let names = shots.map(\.name).joined(separator: ",")
        print("wrote \(path("\(shots.count == 1 ? names : "{\(names)}")-{light,dark}"))")
    }

    static func write(_ bitmap: NSBitmapImageRep?, to path: String) throws {
        try bitmap?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    static func bitmap(of window: NSWindow, webView: WKWebView?) async throws -> NSBitmapImageRep? {
        guard let frameView = window.contentView?.superview,
              let bitmap = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds)
        else { return nil }
        frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
        var webViews = webViews(in: frameView)
        if let webView, webView.window === window, !webViews.contains(webView) { webViews.append(webView) }
        for webView in webViews where !webView.isHiddenOrHasHiddenAncestor {
            // Only the part the enclosing scroll view shows, e.g. of a project's notes; unclipped, it reaches past the view.
            let visible = webView.visibleRect.intersection(webView.bounds)
            guard !visible.isEmpty else { continue }
            let configuration = WKSnapshotConfiguration()
            configuration.rect = visible
            let page = try await webView.takeSnapshot(configuration: configuration)
            var rect = webView.convert(visible, to: frameView)
            if frameView.isFlipped { rect.origin.y = frameView.bounds.height - rect.maxY }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            page.draw(in: rect, from: .zero, operation: .sourceOver, fraction: CGFloat(webView.alphaValue))
            NSGraphicsContext.restoreGraphicsState()
        }
        return bitmap
    }

    private static func webViews(in view: NSView) -> [WKWebView] {
        if let webView = view as? WKWebView { return [webView] }
        return view.subviews.flatMap(webViews)
    }

    /// Polls `condition` every 200 ms until it holds or `seconds` pass.
    static func wait(seconds: Double, until condition: () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(seconds)
        while !condition() && Date.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    static func seconds(since start: Date) -> String {
        String(format: "%.1fs", Date.now.timeIntervalSince(start))
    }
}

enum DebugError: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case .failed(let message): message
        }
    }
}
