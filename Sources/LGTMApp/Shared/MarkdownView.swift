import AppKit
import SwiftUI
import WebKit

/// How notes are laid out: a GitHub README box on a project page, or bare text at the inspector's size.
enum MarkdownStyle: String {
    case document, compact
}

/// NOTES.md rendered as GitHub renders Markdown, in a web view as tall as its content so the enclosing scroll view
/// scrolls it. `id` names what it shows, e.g. a project; a page kept for it is reused when it comes back.
struct MarkdownView: View {
    let markdown: String
    let id: String
    var style = MarkdownStyle.document
    /// Claims a page while this view lives, so two views of the same notes don't share one web view.
    @State private var owner = MarkdownPages.Owner()

    var body: some View {
        let page = MarkdownPages.page(id: id, style: style, owner: owner)
        MarkdownWebHost(page: page, markdown: markdown)
            .frame(height: page.height ?? 1)
            .opacity(page.height == nil ? 0 : 1)
    }
}

private struct MarkdownWebHost: NSViewRepresentable {
    let page: MarkdownPage
    let markdown: String

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        updateNSView(container, context: context)
        return container
    }

    /// Takes the page's web view, which may come from a place it showed in before.
    func updateNSView(_ container: NSView, context: Context) {
        let webView = page.webView
        if webView.superview !== container {
            for subview in container.subviews { subview.removeFromSuperview() }
            webView.removeFromSuperview()
            webView.frame = container.bounds
            webView.autoresizingMask = [.width, .height]
            container.addSubview(webView)
        }
        page.show(markdown)
    }

    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        for subview in container.subviews { subview.removeFromSuperview() }
    }
}

/// One web view showing notes, kept with the height its content last measured.
@MainActor @Observable
final class MarkdownPage {
    let style: MarkdownStyle
    /// The content's height at the web view's current width; nil until the first content has measured.
    private(set) var height: CGFloat?
    @ObservationIgnored private(set) var markdown: String?
    @ObservationIgnored private(set) var isLoaded = false
    @ObservationIgnored private(set) lazy var webView = makeWebView()
    @ObservationIgnored private var bridge: Bridge?

    init(style: MarkdownStyle) {
        self.style = style
    }

    /// Loads `markdown` unless it already shows; the old content and height stay until the new one measures.
    func show(_ markdown: String) {
        guard markdown != self.markdown else { return }
        self.markdown = markdown
        isLoaded = false
        webView.loadHTMLString(Self.document(MarkdownHTML.render(markdown), style: style), baseURL: nil)
    }

    /// The page as loaded: Web/notes.html with its stylesheets inlined and the rendered notes in its body.
    static func document(_ body: String, style: MarkdownStyle) -> String {
        template.replacingOccurrences(of: "{{style}}", with: style.rawValue).replacingOccurrences(of: "{{body}}", with: body)
    }

    private static let template = WebResources.page("notes.html") ?? "<body class=\"{{style}}\">{{body}}</body>"

    /// Measures in the page's own script world, which neither the page nor its CSP can reach.
    private static let measureScript = """
        (() => {
          const post = () => window.webkit.messageHandlers.markdown.postMessage(
            { width: window.innerWidth, height: Math.ceil(document.documentElement.getBoundingClientRect().height) });
          new ResizeObserver(post).observe(document.documentElement);
          addEventListener("load", post);
          post();
        })();
        """

    private func makeWebView() -> MarkdownWebView {
        let bridge = Bridge(page: self)
        self.bridge = bridge
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let controller = configuration.userContentController
        controller.addUserScript(WKUserScript(
            source: Self.measureScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        controller.add(bridge, contentWorld: .defaultClient, name: "markdown")
        let webView = MarkdownWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = bridge
        webView.uiDelegate = bridge
        webView.setValue(false, forKey: "drawsBackground")
        webView.onWidthChange = { [weak self] in self?.measure() }
        return webView
    }

    fileprivate func report(width: CGFloat, height: CGFloat) {
        // A measure taken before the page saw the latest width would size it for the old one.
        guard isLoaded, abs(width - webView.bounds.width) < 1, height > 0, height != self.height else { return }
        self.height = height
    }

    fileprivate func didLoad() {
        isLoaded = true
        measure()
    }

    /// Asks for the height again: a page in a window offscreen may not deliver its resize observations.
    fileprivate func measure(attempt: Int = 0) {
        guard isLoaded else { return }
        webView.evaluateJavaScript(
            "[window.innerWidth, Math.ceil(document.documentElement.getBoundingClientRect().height)]",
            in: nil, in: .defaultClient
        ) { [weak self] result in
            guard let self, case .success(let value) = result, let pair = value as? [Double], pair.count == 2 else { return }
            if abs(pair[0] - webView.bounds.width) >= 1, attempt < 10 {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(50))
                    self.measure(attempt: attempt + 1)
                }
                return
            }
            report(width: pair[0], height: pair[1])
        }
    }

    fileprivate func reload() {
        let markdown = markdown
        self.markdown = nil
        if let markdown { show(markdown) }
    }

    /// The web view's delegates; it holds the page weakly since the content controller retains its handlers.
    @MainActor
    private final class Bridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        weak var page: MarkdownPage?

        init(page: MarkdownPage) {
            self.page = page
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any],
                  let width = (body["width"] as? NSNumber)?.doubleValue,
                  let height = (body["height"] as? NSNumber)?.doubleValue
            else { return }
            page?.report(width: width, height: height)
        }

        /// Only the notes themselves load here; a followed link opens in the browser.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if action.navigationType == .linkActivated {
                Self.open(url)
                return .cancel
            }
            return url.scheme == "about" ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            page?.didLoad()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            page?.reload()
        }

        /// "Open Link in New Window" and ⌘-clicks.
        func webView(
            _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = action.request.url { Self.open(url) }
            return nil
        }

        private static func open(_ url: URL) {
            guard ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return }
            NSWorkspace.shared.open(url)
        }
    }
}

/// Leaves vertical scrolling to the scroll view the notes sit in; a wide table still scrolls sideways.
final class MarkdownWebView: WKWebView {
    var onWidthChange: (() -> Void)?

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) {
            super.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize.width != frame.width
        super.setFrameSize(newSize)
        if changed { onWidthChange?() }
    }
}

/// The pages shown lately, so notes opened again show at once without loading or measuring.
@MainActor
enum MarkdownPages {
    final class Owner {}

    private struct Entry {
        let key: String
        let page: MarkdownPage
        weak var owner: Owner?
    }

    /// Least recently used first.
    private static var entries: [Entry] = []
    /// Each page is a web content process, so only a few stay around unshown.
    private static let limit = 4

    static func page(id: String, style: MarkdownStyle, owner: Owner) -> MarkdownPage {
        let key = "\(style.rawValue):\(id)"
        let index = entries.firstIndex { $0.key == key && $0.owner === owner }
            ?? entries.firstIndex { $0.key == key && $0.owner == nil }
        var entry = index.map { entries.remove(at: $0) } ?? Entry(key: key, page: MarkdownPage(style: style))
        entry.owner = owner
        entries.append(entry)
        while entries.count > limit, let unowned = entries.firstIndex(where: { $0.owner == nil }) {
            entries.remove(at: unowned)
        }
        return entry.page
    }

    static var shownWebViews: [WKWebView] {
        entries.map(\.page.webView).filter { $0.window != nil }
    }

    /// Every page in a window has loaded its notes and measured them.
    static var shownPagesAreReady: Bool {
        entries.allSatisfy { $0.page.webView.window == nil || ($0.page.isLoaded && $0.page.height != nil) }
    }
}
