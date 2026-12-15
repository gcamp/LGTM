import SwiftUI
import WebKit

/// What the page renders for one review; it is re-rendered only when `key` or `version` changes.
struct DiffDocument: Encodable, Equatable {
    var key: String
    var version: Int
    var patch: String?          // nil while the Conversation view shows before the diff has loaded
    var comments: [ReviewComment]
    var threads: DiffThreads
    var viewState: String?      // opaque JSON the page saved when the user last switched away
    var diffless: Bool?         // an inbox thread: its review threads don't lead into a diff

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
    var destination = ReviewDestination.claude.rawValue    // where pending comments go: "claude" or "github"
}

/// The title, description and metadata shown above the diff.
struct DiffHeader: Encodable, Equatable {
    struct Item: Encodable, Equatable {
        var text: String
        var url: String?
        var tone: String?       // "live" adds a green dot
        var linkTitle: String?  // a link after the text, posting `linkAction`
        var linkAction: String?
        var copy: String?       // clicking copies it, e.g. the branch in "branch → base"
        var avatar: String?     // an image before the text, e.g. the author's
        var minor: Bool?        // truncated first when the row runs out of room
    }

    var key: String
    var title: String
    var body: String
    var meta: [Item]
    var editNote: String?
    var number: String?         // "#16315", muted after the title
    var state: String?          // the pill before the metadata: open, draft, merged, closed or trial
    var editable: Bool?         // false hides Edit, when GitHub won't let the viewer change the title
    var hasConversation: Bool?  // false shows the description in Changes, the only view a trial without a draft has
}

/// One file of the rendered diff, as the page reports it.
struct DiffFile: Decodable, Hashable {
    var path: String
    var oldPath: String?
    var status: String          // A, M, D or R
    var adds: Int
    var dels: Int
}

/// Messages diff.html posts through `window.webkit.messageHandlers.lgtm`; `key` names the review they belong to.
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
    var view: String?           // "view": the pane the page switched to itself
    var request: ConversationRequest?   // "conversation": an action on the GitHub conversation
    var name: String?           // "upload": the file's name, its bytes in base64 in `data`
    var data: String?
    var kind: String?           // "suggest": what the typed trigger completes, mention, issue or emoji
}

/// The bundled Web/ pages and the files they link.
enum WebResources {
    /// `name` with its stylesheets and scripts inlined, since `loadHTMLString` has no base URL to load them from.
    static func page(_ name: String) -> String? {
        guard let page = text(name) else { return nil }
        return page
            .replacing(/<link rel="stylesheet" href="(?<name>[\w.-]+)">/) { "<style>\n\(text(String($0.name)) ?? "")</style>" }
            .replacing(/<script src="(?<name>[\w.-]+)"><\/script>/) { "<script>\n\(text(String($0.name)) ?? "")</script>" }
    }

    static func text(_ name: String) -> String? {
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Web") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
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
            renderIfPossible()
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
