import AppKit
import Observation
import SwiftUI
import WebKit

/// T3 Code's own page for one thread, in a web view signed in to T3 as a client of its own.
@MainActor
@Observable
final class T3ThreadPage: NSObject, WKNavigationDelegate, WKUIDelegate {
    enum Phase: Equatable {
        case checking, signedOut, signingIn, shown
        case failed(String)
    }

    /// Enough to read threads, send messages and answer T3's prompts; nothing about files, terminals or settings.
    static let scopes = ["orchestration:read", "orchestration:operate"]
    /// Apart from the default store, which holds the user's github.com sign-in.
    private static let storeId = UUID(uuidString: "6B1E3C52-9C0B-4B6B-9B1D-6D1F2C7B7A31")
    private let dataStore: WKWebsiteDataStore

    private(set) var phase = Phase.checking
    private(set) var isLoading = false
    private(set) var threadId: String?
    /// T3's own background, for what LGTM draws around the page.
    private(set) var background: NSColor?
    @ObservationIgnored private(set) lazy var webView: WKWebView = makeWebView()
    @ObservationIgnored private var loading: NSKeyValueObservation?
    @ObservationIgnored private var coloring: NSKeyValueObservation?
    @ObservationIgnored private var origin: URL?

    /// `dataStore` stands in for the signed-in one in snapshots.
    init(dataStore: WKWebsiteDataStore? = nil) {
        self.dataStore = dataStore ?? Self.storeId.map(WKWebsiteDataStore.init(forIdentifier:)) ?? .nonPersistent()
    }

    /// Shows `threadId`, or the sign-in when T3 doesn't know this web view.
    func show(_ threadId: String) async {
        if phase == .shown, self.threadId == threadId { return }
        self.threadId = threadId
        guard phase != .signingIn else { return }
        do {
            let origin = try T3Server.origin()
            if phase != .shown || self.origin != origin {
                phase = .checking
                self.origin = origin
                guard try await isSignedIn(at: origin) else {
                    phase = .signedOut
                    return
                }
            }
            guard !Task.isCancelled else { return }
            try await openThread(at: origin)
        } catch {
            phase = .failed(error.userMessage)
        }
    }

    /// Pairs the web view with a one-time link, as `t3 pair` does for a browser.
    func signIn() async {
        guard phase != .signingIn else { return }
        phase = .signingIn
        do {
            let origin = try T3Server.origin()
            self.origin = origin
            let output = try await T3Threads.t3(Self.pairingArguments(origin: origin))
            guard let link = Self.pairingLink(in: output, origin: origin) else { throw T3Error.unexpected("no pairing link") }
            webView.load(URLRequest(url: link))
            let deadline = ContinuousClock.now + .seconds(20)
            while try await !isSignedIn(at: origin) {
                guard ContinuousClock.now < deadline else { throw T3Error.unexpected("the sign-in timed out") }
                try await Task.sleep(for: .milliseconds(250))
            }
            try await openThread(at: origin)
        } catch {
            phase = .failed(error.userMessage)
        }
    }

    /// Checks T3 again, for a retry after a failure.
    func retry() async {
        guard let threadId else { return }
        phase = .checking
        await show(threadId)
    }

    /// The page keeps the appearance it loaded with unless told.
    func follow(_ scheme: ColorScheme) {
        webView.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
    }

    /// T3 warns any client without its full access that permissions changed; this is what its Dismiss button stores.
    static func noticeScript(environmentId: String) -> String {
        "try { localStorage.setItem(\(String(reflecting: "t3code:permission-update:v1:\(environmentId)")), 'true') } catch {}"
    }

    /// T3's terminal needs an access LGTM doesn't ask for, so its button and drawer are left out.
    static let hideTerminalScript = """
        {
          const sheet = new CSSStyleSheet();
          sheet.replaceSync('button:has(> .lucide-panel-bottom), [data-thread-terminal-drawer] { display: none !important }');
          document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
        }
        """

    static func pairingArguments(origin: URL) -> [String] {
        ["auth", "pairing", "create", "--ttl", "5m", "--label", "LGTM thread panel", "--base-url", origin.absoluteString]
            + scopes.flatMap { ["--scope", $0] }
    }

    /// The `/pair#token=…` link `t3 auth pairing create` prints, only when it is for the running server.
    static func pairingLink(in output: String, origin: URL) -> URL? {
        output.split(whereSeparator: \.isWhitespace).lazy.compactMap { URL(string: String($0)) }
            .first { isSameOrigin($0, origin) && $0.path() == "/pair" && $0.fragment()?.hasPrefix("token=") == true }
    }

    static func threadURL(origin: URL, environmentId: String, threadId: String) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let environment = environmentId.addingPercentEncoding(withAllowedCharacters: allowed),
              let thread = threadId.addingPercentEncoding(withAllowedCharacters: allowed)
        else { return nil }
        return URL(string: "/\(environment)/\(thread)", relativeTo: origin)?.absoluteURL
    }

    static func isSameOrigin(_ url: URL, _ origin: URL) -> Bool {
        url.scheme == origin.scheme && url.host() == origin.host() && url.port == origin.port
    }

    /// T3's page moves between threads by itself, much faster than loading it again.
    private func openThread(at origin: URL) async throws {
        guard let threadId, let environmentId = T3Home.environmentId(),
              let url = Self.threadURL(origin: origin, environmentId: environmentId, threadId: threadId)
        else { throw T3Error.unexpected("no environment id in \(T3Home.userdata.path)") }
        if phase == .shown, let current = webView.url, Self.isSameOrigin(current, origin) {
            _ = try await webView.callAsyncJavaScript(
                "window.history.pushState({}, '', path)", arguments: ["path": url.path(percentEncoded: true)], contentWorld: .page)
        } else {
            webView.load(URLRequest(url: url))
        }
        phase = .shown
    }

    private struct Session: Decodable {
        var authenticated: Bool
    }

    private func isSignedIn(at origin: URL) async throws -> Bool {
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        var request = URLRequest(url: origin.appendingPathComponent("api/auth/session"))
        request.httpShouldHandleCookies = false
        let own = cookies.filter { $0.domain == origin.host() }
        for (field, value) in HTTPCookie.requestHeaderFields(with: own) { request.setValue(value, forHTTPHeaderField: field) }
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            return try JSONDecoder().decode(Session.self, from: data).authenticated
        } catch is URLError {
            throw T3Error.serverNotRunning
        }
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        let scripts = [Self.hideTerminalScript] + (T3Home.environmentId().map { [Self.noticeScript(environmentId: $0)] } ?? [])
        for script in scripts {
            configuration.userContentController.addUserScript(
                WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        loading = webView.observe(\.isLoading) { [weak self] webView, _ in
            MainActor.assumeIsolated { self?.isLoading = webView.isLoading }
        }
        coloring = webView.observe(\.underPageBackgroundColor) { [weak self] webView, _ in
            MainActor.assumeIsolated { self?.background = webView.underPageBackgroundColor }
        }
        return webView
    }

    // MARK: - Navigation

    /// Only T3's own pages stay here; links in a thread open where they would from T3.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame != false, let url = action.request.url, let origin else { return .allow }
        if Self.isSameOrigin(url, origin) { return .allow }
        if action.navigationType == .linkActivated { NSWorkspace.shared.open(url) }
        return .cancel
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = action.request.url, ["http", "https"].contains(url.scheme) { NSWorkspace.shared.open(url) }
        return nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: Error) {
        guard (error as? URLError)?.code != .cancelled else { return }
        phase = .failed(T3Error.serverNotRunning.userMessage)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        await WebPanels.confirm(message, in: webView)
    }

    /// Attaching files to a message.
    func webView(
        _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo
    ) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.urls : nil
    }
}

/// Hosts the page's web view, which outlives this view so switching reviews keeps T3 loaded.
struct T3ThreadWebView: NSViewRepresentable {
    let page: T3ThreadPage

    func makeNSView(context: Context) -> WKWebView {
        page.webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}
}
