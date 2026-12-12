import SwiftUI
import WebKit

/// What the page renders for one review; it is re-rendered only when `key` or `version` changes.
struct DiffDocument: Encodable, Equatable {
    var key: String
    var version: Int
    var patch: String
    var comments: [ReviewComment]
    var threads: DiffThreads
    var viewState: String?      // opaque JSON the page saved when the user last switched away

    var identity: String { "\(key)#\(version)" }
}

/// Conversation state the page updates in place, without re-rendering the diff.
struct DiffThreads: Encodable, Equatable {
    struct Message: Encodable, Equatable {
        var id: String
        var author: String          // "claude" or "you"
        var body: String
        var time: String
        var pending: Bool
        var commits: [String]
        var at: Date

        enum CodingKeys: String, CodingKey {
            case id, author, body, time, pending, commits
        }

        init(reply: ClaudeReply, index: Int) {
            id = "r\(index)"
            author = "claude"
            body = reply.body
            commits = reply.commits.map { String($0.prefix(8)) }
            pending = false
            at = reply.at ?? .distantFuture
            time = reply.at.map(Self.format) ?? ""
        }

        init(followUp: FollowUp) {
            id = followUp.id
            author = "you"
            body = followUp.text
            commits = []
            pending = followUp.sentAt == nil
            at = followUp.sentAt ?? followUp.createdAt
            time = Self.format(at)
        }

        func prefixed(_ prefix: String) -> Message {
            var message = self
            message.body = prefix + body
            return message
        }

        static func chronological(_ lhs: Message, _ rhs: Message) -> Bool {
            lhs.at < rhs.at
        }

        private static func format(_ date: Date) -> String {
            date.formatted(date: .abbreviated, time: .shortened)
        }
    }

    var key: String
    var comments: [ReviewComment]
    var threads: [String: [Message]]    // by ReviewComment.id
    var overall: [Message]
}

/// The title, description and metadata shown above the diff.
struct DiffHeader: Encodable, Equatable {
    struct Item: Encodable, Equatable {
        var text: String
        var url: String?
        var tone: String?       // "live" adds a green dot
        var linkTitle: String?  // a link after the text, posting `linkAction`
        var linkAction: String?
    }

    var key: String
    var title: String
    var body: String
    var meta: [Item]
    var editNote: String?
}

/// One file of the rendered diff, as the page reports it.
struct DiffFile: Decodable, Hashable {
    var path: String
    var oldPath: String?
    var status: String          // A, M, D or R
    var adds: Int
    var dels: Int
}

/// Messages diff.html posts through `window.webkit.messageHandlers.prdesk`; `key` names the review they belong to.
struct DiffWebEvent: Decodable {
    var type: String
    var key: String?
    var comments: [ReviewComment]?
    var files: [DiffFile]?
    var outdated: [String]?
    var index: Int?
    var state: String?
    var title: String?
    var body: String?
    var id: String?
    var text: String?
    var send: Bool?
    var resolved: Bool?
}

/// Owns the single web view that shows whichever review is selected, and bridges it to Swift.
@MainActor
final class DiffPage: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    var onEvent: (@MainActor (DiffWebEvent) -> Void)?
    private(set) lazy var webView: WKWebView = makeWebView()
    private(set) var isReady = false
    private var pendingDocument: DiffDocument?
    private var pendingHeader: DiffHeader?
    private var renderedIdentity: String?
    private var renderedHeader: DiffHeader?
    private var renderedThreads: DiffThreads?

    func show(_ document: DiffDocument?, header: DiffHeader?) {
        pendingDocument = document
        pendingHeader = header
        renderIfPossible()
    }

    /// Calls `window.prdesk.<function>(argument)`; dropped until the page is ready.
    func call(_ function: String, _ argument: Any? = nil) {
        guard isReady else { return }
        let script = argument == nil ? "window.prdesk.\(function)()" : "window.prdesk.\(function)(argument)"
        webView.callAsyncJavaScript(
            script, arguments: argument.map { ["argument": $0] } ?? [:], in: nil, in: .page, completionHandler: nil)
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(WeakScriptHandler(self), name: "prdesk")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        if let html = Self.pageHTML() {
            webView.loadHTMLString(html, baseURL: nil)
        }
        return webView
    }

    private static func pageHTML() -> String? {
        guard let url = Bundle.module.url(forResource: "diff", withExtension: "html", subdirectory: "Web") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private func renderIfPossible() {
        guard isReady else { return }
        if pendingDocument?.identity != renderedIdentity {
            renderedIdentity = pendingDocument?.identity
            renderedHeader = nil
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
        guard pendingDocument != nil, let pendingHeader, pendingHeader != renderedHeader,
              let json = Self.jsonObject(pendingHeader)
        else { return }
        renderedHeader = pendingHeader
        call("setHeader", json)
    }

    /// Passed as an object so the page receives it already parsed.
    private static func jsonObject(_ value: some Encodable) -> Any? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let json = message.body as? String,
              let event = try? JSONDecoder().decode(DiffWebEvent.self, from: Data(json.utf8))
        else { return }
        if event.type == "ready" {
            isReady = true
            renderIfPossible()
            return
        }
        onEvent?(event)
    }

    /// Links in the description open in the browser instead of replacing the diff.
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

    func makeNSView(context: Context) -> WKWebView {
        page.webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        page.show(document, header: header)
    }
}
