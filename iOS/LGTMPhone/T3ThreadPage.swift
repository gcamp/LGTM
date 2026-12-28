import LGTMSync
import Observation
import SwiftUI
import UIKit
import WebKit

enum T3SignInError: LocalizedError {
    case noAnswer, timedOut
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .noAnswer: "The Mac didn't answer. It has to be awake."
        case .timedOut: "T3 Code didn't finish signing in."
        case .refused(let reason): reason
        }
    }
}

/// T3 Code's own page for one thread, from the Mac's T3 server over the tailnet: the phone's version of the Mac's panel.
@MainActor
@Observable
final class T3ThreadPage: NSObject, WKNavigationDelegate, WKUIDelegate {
    enum Phase: Equatable {
        case checking, signedOut, signingIn, shown
        case failed(String)
    }

    private(set) var phase = Phase.checking
    private(set) var isLoading = false
    private(set) var thread: T3Thread?
    @ObservationIgnored private var origin: URL?
    @ObservationIgnored private var loading: NSKeyValueObservation?
    /// Made for the environment its scripts name.
    @ObservationIgnored private var made: (view: WKWebView, environmentId: String)?

    /// Apart from the default store, so signing out of T3 clears nothing else.
    private static let storeId = UUID(uuidString: "2F0C7A64-5E0B-4B0E-9C53-0C1B7D2E8A11")
    private let dataStore: WKWebsiteDataStore

    override init() {
        dataStore = Self.storeId.map { WKWebsiteDataStore(forIdentifier: $0) } ?? .nonPersistent()
    }

    var webView: WKWebView? { made?.view }

    /// Shows `thread`, or the sign-in when T3 doesn't know this phone.
    func show(_ thread: T3Thread, at origin: URL) async {
        if phase == .shown, self.thread == thread, self.origin == origin { return }
        let isLoaded = phase == .shown && self.origin == origin && made?.environmentId == thread.environmentId
        self.thread = thread
        self.origin = origin
        guard phase != .signingIn else { return }
        do {
            if !isLoaded {
                phase = .checking
                guard try await isSignedIn(at: origin) else {
                    phase = .signedOut
                    return
                }
            }
            guard !Task.isCancelled else { return }
            try await openThread()
        } catch {
            fail(error)
        }
    }

    /// Pairs the web view with the one-time link `askMac` gets, which must be for the server shown.
    func signIn(askMac: () async throws -> URL) async {
        guard phase != .signingIn, let origin, let thread else { return }
        phase = .signingIn
        do {
            let link = try await askMac()
            guard T3Page.isPairingLink(link, of: origin) else { throw T3SignInError.refused("The Mac's T3 address changed. Try again.") }
            view(for: thread).load(URLRequest(url: link))
            let deadline = ContinuousClock.now + .seconds(20)
            while try await !isSignedIn(at: origin) {
                guard ContinuousClock.now < deadline else { throw T3SignInError.timedOut }
                try await Task.sleep(for: .milliseconds(250))
            }
            try await openThread()
        } catch {
            fail(error)
        }
    }

    /// Checks T3 again, for a retry after a failure.
    func retry() async {
        guard let thread, let origin else { return }
        phase = .checking
        await show(thread, at: origin)
    }

    func signOut() {
        made = nil
        thread = nil
        origin = nil
        phase = .checking
        dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
    }

    private func fail(_ error: any Error) {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            // The sheet closed; the next one checks again.
            phase = .checking
        } else if error is URLError {
            phase = .failed("The phone can't reach T3 Code on the Mac. The Mac has to be awake, and Tailscale on here.")
        } else {
            phase = .failed(error.localizedDescription)
        }
    }

    private func openThread() async throws {
        guard let thread, let origin, let url = thread.pageURL(on: origin) else { return }
        let webView = view(for: thread)
        if phase == .shown, let current = webView.url, T3Page.isSameOrigin(current, origin) {
            _ = try await webView.callAsyncJavaScript(
                T3Page.openScript, arguments: ["path": url.path(percentEncoded: true)], contentWorld: .page)
        } else {
            webView.load(URLRequest(url: url))
        }
        phase = .shown
    }

    private func isSignedIn(at origin: URL) async throws -> Bool {
        try await T3Page.isSignedIn(at: origin, cookies: dataStore.httpCookieStore.allCookies())
    }

    private func view(for thread: T3Thread) -> WKWebView {
        if let made, made.environmentId == thread.environmentId { return made.view }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        for script in T3Page.scripts(environmentId: thread.environmentId) {
            configuration.userContentController.addUserScript(
                WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        loading = webView.observe(\.isLoading) { [weak self] webView, _ in
            MainActor.assumeIsolated { self?.isLoading = webView.isLoading }
        }
        made = (webView, thread.environmentId)
        return webView
    }

    // MARK: - Navigation

    /// Only T3's own pages stay here; links in a thread open where they would from T3.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame != false, let url = action.request.url, let origin else { return .allow }
        if T3Page.isSameOrigin(url, origin) { return .allow }
        if action.navigationType == .linkActivated { await UIApplication.shared.open(url) }
        return .cancel
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = action.request.url, ["http", "https"].contains(url.scheme) { UIApplication.shared.open(url) }
        return nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation?, withError error: any Error) {
        guard (error as? URLError)?.code != .cancelled else { return }
        fail(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    func webView(
        _ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        guard var presenter = webView.window?.rootViewController else { return false }
        while let presented = presenter.presentedViewController { presenter = presented }
        return await withCheckedContinuation { answer in
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in answer.resume(returning: false) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in answer.resume(returning: true) })
            presenter.present(alert, animated: true)
        }
    }
}

/// Hosts the page's web view, which outlives the sheet so T3 stays loaded.
private struct T3ThreadWebView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ webView: WKWebView, context: Context) {}
}

/// A T3 thread, live, over the review it works on.
struct T3ThreadSheet: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let title: String
    let thread: T3Thread
    let origin: URL

    private var page: T3ThreadPage { model.threadPage }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done", systemImage: "xmark") { dismiss() } }
                    if let url = thread.phoneURL {
                        ToolbarItem(placement: .primaryAction) {
                            Link(destination: url) { Label("Open in T3", systemImage: "arrow.up.forward.app") }
                        }
                    }
                }
        }
        .task(id: thread) { await page.show(thread, at: origin) }
    }

    @ViewBuilder private var content: some View {
        switch page.phase {
        case .checking:
            ProgressView()
        case .signedOut:
            ContentUnavailableView {
                Label("Show T3 Threads Here", systemImage: "text.bubble")
            } description: {
                Text("LGTM signs in to T3 Code on your Mac to read threads, send messages and answer Claude's prompts.")
            } actions: {
                Button("Sign In to T3") { Task { await page.signIn(askMac: model.t3SignInLink) } }.buttonStyle(.borderedProminent)
            }
        case .signingIn:
            ProgressView("Signing in to T3…")
        case .failed(let reason):
            ContentUnavailableView {
                Label("Couldn't Show the Thread", systemImage: "exclamationmark.triangle")
            } description: {
                Text(reason)
            } actions: {
                Button("Try Again") { Task { await page.retry() } }
            }
        case .shown:
            if let webView = page.webView {
                T3ThreadWebView(webView: webView)
                    .ignoresSafeArea(.container, edges: .bottom)
                    .overlay { if page.isLoading { ProgressView() } }
            }
        }
    }
}
