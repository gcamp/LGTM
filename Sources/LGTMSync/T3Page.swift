import Foundation

/// What the Mac's thread panel and the phone's thread sheet share of showing T3 Code's own page in a web view.
public enum T3Page {
    /// Enough to read threads, send messages and answer T3's prompts; nothing about files, terminals or settings.
    public static let scopes = ["orchestration:read", "orchestration:operate"]

    /// Run before the page loads: hides what the access doesn't cover.
    public static func scripts(environmentId: String?) -> [String] {
        [hideTerminalScript] + (environmentId.map { [noticeScript(environmentId: $0)] } ?? [])
    }

    /// T3 warns any client without its full access that permissions changed; this is what its Dismiss button stores.
    static func noticeScript(environmentId: String) -> String {
        "try { localStorage.setItem(\(String(reflecting: "t3code:permission-update:v1:\(environmentId)")), 'true') } catch {}"
    }

    /// T3's terminal needs an access LGTM doesn't ask for, so its button and drawer are left out.
    private static let hideTerminalScript = """
        {
          const sheet = new CSSStyleSheet();
          sheet.replaceSync('button:has(> .lucide-panel-bottom), [data-thread-terminal-drawer] { display: none !important }');
          document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
        }
        """

    /// Moves a loaded page to the thread at `path`, much faster than loading it again.
    public static let openScript = "window.history.pushState({}, '', path)"

    public static func isSameOrigin(_ url: URL, _ origin: URL) -> Bool {
        url.scheme == origin.scheme && url.host() == origin.host() && url.port == origin.port
    }

    /// A one-time `/pair#token=…` link of the T3 server at `origin`.
    public static func isPairingLink(_ url: URL, of origin: URL) -> Bool {
        isSameOrigin(url, origin) && url.path() == "/pair" && url.fragment()?.hasPrefix("token=") == true
    }

    private struct Session: Decodable {
        var authenticated: Bool
    }

    /// Whether the T3 server at `origin` knows the web view these cookies are from; throws `URLError` when it can't be reached.
    public static func isSignedIn(at origin: URL, cookies: [HTTPCookie]) async throws -> Bool {
        var request = URLRequest(url: origin.appendingPathComponent("api/auth/session"), timeoutInterval: 10)
        request.httpShouldHandleCookies = false
        let own = cookies.filter { $0.domain == origin.host() }
        for (field, value) in HTTPCookie.requestHeaderFields(with: own) { request.setValue(value, forHTTPHeaderField: field) }
        let (data, _) = try await URLSession.shared.data(for: request)
        return try JSONDecoder().decode(Session.self, from: data).authenticated
    }
}
