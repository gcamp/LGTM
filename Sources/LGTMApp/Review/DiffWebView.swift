import SwiftUI
import WebKit

/// Messages diff.html posts through `window.webkit.messageHandlers.lgtm`; `key` names the review they belong to.
struct DiffWebEvent: Decodable {
    var type: String
    var key: String?
    var comments: [ReviewComment]?
    var files: [DiffFile]?
    var outdated: [String]?
    var index: Int?
    var offset: CGFloat?
    var state: String?
    var title: String?
    var body: String?
    var id: String?
    var text: String?
    var send: Bool?
    var resolved: Bool?
    var view: String?           // "view": the pane the page switched to itself
    var request: ConversationRequest?   // "conversation": an action on the GitHub conversation
    var name: String?           // "upload": the file's name, its bytes in base64 in `data`
    var data: String?
    var kind: String?           // "suggest": what the typed trigger completes, mention, issue or emoji
}

/// Owns the single web view that shows whichever review is selected, and bridges it to Swift.
@MainActor
final class DiffPage: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    var onEvent: (@MainActor (DiffWebEvent) -> Void)?
    /// A followed link, and whether it was ⌘-clicked.
    var onOpenLink: (@MainActor (URL, Bool) -> Void)?
    private(set) lazy var webView: WKWebView = makeWebView()
    private(set) var isReady = false
    private var pendingDocument: DiffDocument?
    private var pendingHeader: DiffHeader?
    private var pendingTimeline: ConversationDocument?
    private var pendingPane = ReviewPane.changes
    private var renderedIdentity: String?
    private var renderedHeader: DiffHeader?
    private var renderedThreads: DiffThreads?
    private var renderedTimeline: ConversationDocument?
    private var renderedPane = ReviewPane.changes
    @Observable final class ReplyScroll {
        var offset: CGFloat = 0
        var hasPinnedBanners = false
    }
    let replyScroll = ReplyScroll()
    var pinnedInset: CGFloat = 0 {
        didSet {
            guard pinnedInset != oldValue else { return }
            replyScroll.hasPinnedBanners = pinnedInset > 0
            applyTopInset()
        }
    }
    /// The full spacer stays in the document even after the reply has scrolled out.
    var topInset: CGFloat = 0 {
        didSet { if topInset != oldValue { applyTopInset() } }
    }

    func show(_ document: DiffDocument?, header: DiffHeader?, timeline: ConversationDocument? = nil, pane: ReviewPane = .changes) {
        pendingDocument = document
        pendingHeader = header
        pendingTimeline = timeline
        pendingPane = pane
        renderIfPossible()
    }

    /// Calls `window.lgtm.<function>(argument)`; dropped until the page is ready.
    func call(_ function: String, _ argument: Any? = nil) {
        guard isReady else { return }
        let script = argument == nil ? "window.lgtm.\(function)()" : "window.lgtm.\(function)(argument)"
        webView.callAsyncJavaScript(
            script, arguments: argument.map { ["argument": $0] } ?? [:], in: nil, in: .page, completionHandler: nil)
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(WeakScriptHandler(self), name: "lgtm")
        configuration.setURLSchemeHandler(GitHubAssetSchemeHandler(), forURLScheme: GitHubAssets.scheme)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        if let html = Self.pageHTML() {
            webView.loadHTMLString(html, baseURL: nil)
        }
        return webView
    }

    static func pageHTML() -> String? {
        WebResources.page("diff.html")
    }

    private func applyTopInset() {
        guard isReady else { return }
        call("setBannerInsets", ["total": topInset, "pinned": pinnedInset])
    }

    private func renderIfPossible() {
        guard isReady else { return }
        if pendingPane != renderedPane {
            renderedPane = pendingPane
            call("setView", pendingPane.rawValue)
        }
        if pendingDocument?.identity != renderedIdentity {
            renderedIdentity = pendingDocument?.identity
            renderedHeader = nil
            renderedTimeline = nil
            renderedThreads = pendingDocument?.threads
            if let pendingDocument, let json = Self.jsonObject(pendingDocument) {
                call("render", json)
            } else {
                call("clear")
            }
        } else if let threads = pendingDocument?.threads, threads != renderedThreads, let json = Self.jsonObject(threads) {
            renderedThreads = threads
            call("setThreads", json)
        }
        if pendingDocument != nil, let pendingTimeline, pendingTimeline != renderedTimeline,
           let json = Self.jsonObject(pendingTimeline, encoder: Self.millisecondEncoder) {
            renderedTimeline = pendingTimeline
            call("setTimeline", json)
        }
        guard pendingDocument != nil, let pendingHeader, pendingHeader != renderedHeader,
              let json = Self.jsonObject(pendingHeader)
        else { return }
        renderedHeader = pendingHeader
        call("setHeader", json)
    }

    /// The timeline's dates go to the page as JavaScript timestamps.
    private static let millisecondEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }()

    /// Passed as an object so the page receives it already parsed.
    private static func jsonObject(_ value: some Encodable, encoder: JSONEncoder = JSONEncoder()) -> Any? {
        guard let data = try? encoder.encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let json = message.body as? String,
              let event = try? JSONDecoder().decode(DiffWebEvent.self, from: Data(json.utf8))
        else { return }
        if event.type == "ready" {
            isReady = true
            applyTopInset()
            renderIfPossible()
            return
        }
        if event.type == "replyScroll", let offset = event.offset {
            replyScroll.offset = offset
            return
        }
        onEvent?(event)
    }

    /// Links never replace the diff: the window decides where they open.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
        if let onOpenLink {
            onOpenLink(url, action.modifierFlags.contains(.command))
        } else {
            NSWorkspace.shared.open(url)
        }
        return .cancel
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        await WebPanels.confirm(message, in: webView)
    }

    /// "Click to add files" under a comment box.
    func webView(
        _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo
    ) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.png, .jpeg, .gif, .webP, .svg, .mpeg4Movie, .quickTimeMovie, .init(filenameExtension: "webm")]
            .compactMap { $0 }
        return panel.runModal() == .OK ? panel.urls : nil
    }

    /// The content controller retains its handlers; this breaks the cycle back to the page.
    private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
        weak var target: (any WKScriptMessageHandler)?

        init(_ target: any WKScriptMessageHandler) {
            self.target = target
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(controller, didReceive: message)
        }
    }
}

/// Hosts the page's web view; the page outlives this view so switching reviews keeps one WKWebView.
struct DiffWebView: NSViewRepresentable {
    let page: DiffPage
    let document: DiffDocument?
    let header: DiffHeader?
    var timeline: ConversationDocument?
    var pane = ReviewPane.changes

    func makeNSView(context: Context) -> WKWebView {
        page.webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        page.show(document, header: header, timeline: timeline, pane: pane)
    }
}
