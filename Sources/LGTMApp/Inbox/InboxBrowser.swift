import AppKit
import Observation
import SwiftUI
import WebKit

/// The GitHub page of the inbox thread opened in the main window. One web view on the default, persistent data store,
/// so signing in to github.com once lasts.
@MainActor
@Observable
final class InboxBrowser: NSObject, WKNavigationDelegate, WKUIDelegate {
    private(set) var threadId: InboxItem.ID?
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    private(set) var isLoading = false
    private(set) var currentURL: URL?
    @ObservationIgnored private(set) lazy var webView: WKWebView = makeWebView()
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    /// Called with the thread whose notification bar's Done the user pressed, instead of GitHub's own handler.
    @ObservationIgnored var onDone: ((InboxItem.ID) -> Void)?

    func show(_ url: URL, threadId: InboxItem.ID? = nil) {
        self.threadId = threadId
        webView.load(URLRequest(url: url))
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let controller = configuration.userContentController
        controller.addUserScript(WKUserScript(
            source: DoneWatcher.script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        controller.add(DoneWatcher(browser: self), contentWorld: .page, name: DoneWatcher.name)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        observations = [
            watch(\.canGoBack, of: webView), watch(\.canGoForward, of: webView), watch(\.isLoading, of: webView),
            watch(\.url, of: webView),
        ]
        return webView
    }

    private func watch<Value>(_ keyPath: KeyPath<WKWebView, Value>, of webView: WKWebView) -> NSKeyValueObservation {
        webView.observe(keyPath) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.syncState() }
        }
    }

    private func syncState() {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        isLoading = webView.isLoading
        currentURL = webView.url
    }

    /// github.com pages stay here; anything else opens in the default browser.
    static func staysInView(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host()?.lowercased() else { return false }
        return host == "github.com" || host.hasSuffix(".github.com")
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        // The Done form submitted without GitHub's script, e.g. while the page is still loading.
        if let url = action.request.url, InboxDoneAction.matches(url), let page = webView.url {
            pressedDone(on: page)
            return .cancel
        }
        guard action.targetFrame?.isMainFrame != false, let url = action.request.url, !Self.staysInView(url) else { return .allow }
        // Only links the user follows leave: a sign-in may redirect through an identity provider and back.
        guard action.navigationType == .linkActivated else { return .allow }
        NSWorkspace.shared.open(url)
        return .cancel
    }

    /// `target="_blank"` links: GitHub ones replace the page, others go to the browser.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let url = action.request.url else { return nil }
        if Self.staysInView(url) {
            webView.load(action.request)
        } else {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    /// LGTM marks the thread done itself, through the API like its own Mark as Done, then opens the next thread.
    fileprivate func pressedDone(on page: URL) {
        guard let id = NotificationReferrer.threadId(in: page) ?? threadId else { return }
        onDone?(id)
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        await WebPanels.confirm(message, in: webView)
    }

    /// Attaching files to a comment.
    func webView(
        _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo
    ) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.urls : nil
    }
}

/// Catches the notification bar's Done on GitHub pages: its form is stopped before GitHub's handler sees it, and a
/// request to the same URL by other means is reported as it goes out.
private final class DoneWatcher: NSObject, WKScriptMessageHandler {
    static let name = "lgtmInboxDone"
    private weak var browser: InboxBrowser?

    init(browser: InboxBrowser) {
        self.browser = browser
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: String],
              let action = body["action"].flatMap(URL.init(string:)), InboxDoneAction.matches(action),
              let page = body["page"].flatMap(URL.init(string:))
        else { return }
        MainActor.assumeIsolated { browser?.pressedDone(on: page) }
    }

    static let script = """
        (() => {
          const pattern = new RegExp(\(String(reflecting: InboxDoneAction.pathPattern)));
          function isDone(url) {
            try {
              const parsed = new URL(url, location.href);
              return parsed.origin === location.origin && pattern.test(parsed.pathname);
            } catch (error) {
              return false;
            }
          }
          function referrerPage() {
            if (location.search.includes('notification_referrer_id=')) return location.href;
            const watcher = document.querySelector('notification-shelf-watcher[src*="notification_referrer_id="]');
            return watcher ? watcher.src || watcher.getAttribute('src') : null;
          }
          function report(url) {
            const page = referrerPage();
            if (!page) return false;
            window.webkit.messageHandlers.\(name).postMessage({ action: new URL(url, location.href).href, page: page });
            return true;
          }
          function onSubmit(event) {
            const form = event.target;
            if (!(form instanceof HTMLFormElement)) return;
            const action = form.getAttribute('action') || '';
            if (isDone(action) && report(action)) {
              event.preventDefault();
              event.stopImmediatePropagation();
            }
          }
          window.addEventListener('submit', onSubmit, true);
          const originalFetch = window.fetch;
          window.fetch = function (input, init) {
            const url = input instanceof Request ? input.url : String(input);
            if (isDone(url)) report(url);
            return originalFetch.apply(this, arguments);
          };
          const originalOpen = XMLHttpRequest.prototype.open;
          XMLHttpRequest.prototype.open = function (method, url) {
            if (isDone(String(url))) report(String(url));
            return originalOpen.apply(this, arguments);
          };
        })();
        """
}

enum WebPanels {
    /// WebKit answers `confirm()` with false unless the host shows the panel.
    @MainActor static func confirm(_ message: String, in webView: WKWebView) async -> Bool {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        guard let window = webView.window else { return alert.runModal() == .alertFirstButtonReturn }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }
}

/// An opened inbox thread: a slim toolbar above its GitHub page.
struct InboxPane: View {
    @Environment(InboxPoller.self) private var inbox
    let item: InboxItem
    let browser: InboxBrowser

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            InboxWebView(browser: browser)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            BrowserNavigation(browser: browser)
            Image(systemName: item.glyph.symbol)
                .foregroundStyle(item.glyph.color)
                .padding(.leading, 4)
            Text(item.title)
                .fontWeight(.semibold)
                .lineLimit(1)
                .help(item.title)
            Text(item.location)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
            if item.doneOnGitHub {
                Label("Done on GitHub", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Spacer(minLength: 8)
            Button("Open in Browser", systemImage: "safari") { inbox.openInBrowser(item, at: browser.currentURL) }
                .help("Open in Browser (⇧⌘O)")
            Button("Mark as Done", systemImage: "checkmark") { inbox.markDone([item]) }
                .help("Mark as Done (⇧⌘D)")
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

/// Back, forward, and reload or stop, as icons for a browser pane's toolbar.
struct BrowserNavigation: View {
    let browser: InboxBrowser
    var back = "chevron.left"
    var forward = "chevron.right"

    var body: some View {
        Group {
            Button("Back", systemImage: back) { browser.webView.goBack() }
                .disabled(!browser.canGoBack)
            Button("Forward", systemImage: forward) { browser.webView.goForward() }
                .disabled(!browser.canGoForward)
            if browser.isLoading {
                Button("Stop", systemImage: "xmark") { browser.webView.stopLoading() }
            } else {
                Button("Reload", systemImage: "arrow.clockwise") { browser.webView.reload() }
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .frame(width: 22)
    }
}

/// Hosts the browser's web view, which outlives this view so switching threads keeps one WKWebView.
struct InboxWebView: NSViewRepresentable {
    let browser: InboxBrowser

    func makeNSView(context: Context) -> WKWebView {
        browser.webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}
}
