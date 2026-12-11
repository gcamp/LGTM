import SwiftUI
import WebKit

/// What the page renders; `version` changes only when the diff itself must be re-rendered.
struct DiffDocument: Encodable, Equatable {
    var version: Int
    var patch: String
    var comments: [ReviewComment]
}

/// Messages diff.html posts through `window.webkit.messageHandlers.prdesk`.
struct DiffWebEvent: Decodable {
    var type: String
    var comments: [ReviewComment]?
}

/// Hosts Review/Web/diff.html and bridges it to Swift.
struct DiffWebView: NSViewRepresentable {
    let document: DiffDocument?
    let onEvent: @MainActor (DiffWebEvent) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        Self.makeWebView(coordinator: context.coordinator)
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onEvent = onEvent
        context.coordinator.show(document)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "prdesk")
    }

    static func makeWebView(coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(WeakScriptHandler(coordinator), name: "prdesk")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.setValue(false, forKey: "drawsBackground")
        coordinator.webView = webView
        if let html = pageHTML() {
            webView.loadHTMLString(html, baseURL: nil)
        }
        return webView
    }

    private static func pageHTML() -> String? {
        guard let url = Bundle.module.url(forResource: "diff", withExtension: "html", subdirectory: "Web") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        weak var webView: WKWebView?
        var onEvent: (@MainActor (DiffWebEvent) -> Void)?
        private var isReady = false
        private var pending: DiffDocument?
        private var renderedVersion: Int?

        func show(_ document: DiffDocument?) {
            pending = document
            renderIfPossible()
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let json = message.body as? String,
                  let event = try? JSONDecoder().decode(DiffWebEvent.self, from: Data(json.utf8))
            else { return }
            if event.type == "ready" {
                isReady = true
                renderIfPossible()
            }
            onEvent?(event)
        }

        /// Links in the page (none are expected) open in the browser instead of replacing the diff.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
            NSWorkspace.shared.open(url)
            return .cancel
        }

        /// WebKit answers `confirm()` with false unless the host shows the panel.
        func webView(
            _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo
        ) async -> Bool {
            let alert = NSAlert()
            alert.messageText = message
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Cancel")
            guard let window = webView.window else { return alert.runModal() == .alertFirstButtonReturn }
            return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
        }

        private func renderIfPossible() {
            guard isReady, let webView, let pending, pending.version != renderedVersion,
                  let data = try? JSONEncoder().encode(pending)
            else { return }
            renderedVersion = pending.version
            webView.callAsyncJavaScript(
                "window.prdesk.render(JSON.parse(json))", arguments: ["json": String(decoding: data, as: UTF8.self)],
                in: nil, in: .page, completionHandler: nil)
        }
    }

    /// The content controller retains its handlers; this breaks the cycle back to the coordinator.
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
