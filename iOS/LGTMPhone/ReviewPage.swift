import LGTMSync
import SwiftUI
import UIKit
import WebKit

/// The Mac's review page (Web/diff.html) in a web view, fed the documents the Mac rendered, and its messages passed on.
@MainActor
final class ReviewPage: NSObject, WKScriptMessageHandler, WKNavigationDelegate, UIScrollViewDelegate {
    /// A message the page posted, as JSON; `type` says what it is.
    var onEvent: ((JSONValue) -> Void)?
    private(set) lazy var webView: WKWebView = makeWebView()
    private var isReady = false
    private var pending: (diff: JSONValue, header: JSONValue?, timeline: JSONValue?)?
    private var pane = "changes"
    /// What the review's notification is about, for the page to scroll to; handed to it once, with the next document.
    var event: RemoteIndex.Event?

    func show(diff: JSONValue, header: JSONValue?, timeline: JSONValue?, pane: String) {
        pending = (diff, header, timeline)
        self.pane = pane
        renderIfReady()
    }

    func setPane(_ pane: String) {
        guard pane != self.pane else { return }
        self.pane = pane
        call("setView", pane)
    }

    /// Calls `window.lgtm.<function>(argument)`; dropped until the page is ready.
    func call(_ function: String, _ argument: Any? = nil) {
        guard isReady else { return }
        let script = argument == nil ? "window.lgtm.\(function)()" : "window.lgtm.\(function)(argument)"
        webView.callAsyncJavaScript(script, arguments: argument.map { ["argument": $0] } ?? [:], in: nil, in: .page, completionHandler: nil)
    }

    private func renderIfReady() {
        guard isReady, let pending else { return }
        call("setView", pane)
        call("render", pending.diff.foundationObject)
        if let header = pending.header { call("setHeader", header.foundationObject) }
        if let event {
            let anchor = event.url.fragment().map { "#\($0)" }
            call("setEvent", ["anchor": anchor ?? NSNull(), "at": event.at.timeIntervalSince1970 * 1000] as [String: Any])
            self.event = nil
        }
        if let timeline = pending.timeline { call("setTimeline", timeline.foundationObject) }
        self.pending = nil
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(WeakScriptHandler(self), name: "lgtm")
        // Before the page's scripts run, so they and diff.css lay out and word things for a phone.
        configuration.userContentController.addUserScript(WKUserScript(
            source: "document.documentElement.classList.add('phone')", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        // The page was made for a window; on the phone it lays out at the screen's width. The scale is fixed: iOS would
        // otherwise zoom in on a focused field whose text is under 16px, and stay there.
        configuration.userContentController.addUserScript(WKUserScript(
            source: """
                const meta = document.createElement("meta");
                meta.name = "viewport";
                meta.content = "width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover";
                document.head.appendChild(meta);
                """,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .clear
        // The page scrolls inside #main, so an inset scroll view would stop it above the home indicator.
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        addStatusBarTapCatcher(to: webView)
        if let html = Self.html { webView.loadHTMLString(html, baseURL: nil) }
        return webView
    }

    private static let html = Bundle.main.url(forResource: "Web", withExtension: nil).flatMap { WebPage.assemble("diff.html", in: $0) }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let json = message.body as? String,
              let event = try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        else { return }
        if event["type"]?.stringValue == "ready" {
            isReady = true
            renderIfReady()
            return
        }
        onEvent?(event)
    }

    /// iOS sends a status bar tap only to a scroll view away from its top. The web view's own never moves, as #main is what
    /// scrolls, so this one rests a point down behind the page to get the tap.
    private func addStatusBarTapCatcher(to webView: WKWebView) {
        webView.scrollView.scrollsToTop = false
        // As wide as the page: iOS picks the scroll view under the tap.
        let catcher = UIScrollView(frame: CGRect(x: 0, y: 0, width: webView.bounds.width, height: 1))
        catcher.autoresizingMask = .flexibleWidth
        catcher.contentInsetAdjustmentBehavior = .never
        catcher.contentSize = CGSize(width: 0, height: 2)
        catcher.contentOffset.y = 1
        catcher.accessibilityElementsHidden = true
        catcher.delegate = self
        webView.insertSubview(catcher, at: 0)
    }

    /// The page scrolls instead, and the catcher stays put for the next tap.
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        call("scrollToTop")
        return false
    }

    /// Links leave the app: GitHub opens in Safari or GitHub's app.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
        await UIApplication.shared.open(url)
        return .cancel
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

/// Hosts the page's web view, which outlives SwiftUI's updates.
struct ReviewWebView: UIViewRepresentable {
    let page: ReviewPage

    func makeUIView(context: Context) -> WKWebView { page.webView }
    func updateUIView(_ webView: WKWebView, context: Context) {}
}
