import Foundation
import LGTMCore
import WebKit

/// GitHub's user attachments, fetched with gh's token: the signed URLs in `bodyHTML` expire five minutes after the fetch.
actor GitHubAssets {
    static let shared = GitHubAssets()
    static let scheme = "lgtm-asset"
    /// GitHub signs for five minutes; a little less leaves room for the request in flight.
    private static let signedLifetime: TimeInterval = 4 * 60

    struct Asset: Sendable {
        var data: Data
        var mimeType: String
    }

    private final class Entry {
        let asset: Asset
        init(_ asset: Asset) { self.asset = asset }
    }

    private let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.totalCostLimit = 128 * 1024 * 1024
        return cache
    }()
    private var loads: [String: Task<Asset, Error>] = [:]
    private var signed: [String: (url: URL, expires: Date)] = [:]
    private var token: String?

    /// The attachment's id from `lgtm-asset://<id>`, which the page writes for every GitHub attachment it shows.
    nonisolated static func id(of url: URL) -> String? {
        guard url.scheme == scheme, let host = url.host(), let id = UUID(uuidString: host) else { return nil }
        return id.uuidString.lowercased()
    }

    /// The whole file, kept in memory: images, which a timeline shows again on every render.
    func asset(_ id: String) async throws -> Asset {
        if let entry = cache.object(forKey: id as NSString) { return entry.asset }
        if let load = loads[id] { return try await load.value }
        let load = Task { try await download(id) }
        loads[id] = load
        defer { loads[id] = nil }
        let asset = try await load.value
        cache.setObject(Entry(asset), forKey: id as NSString, cost: asset.data.count)
        return asset
    }

    private func download(_ id: String) async throws -> Asset {
        let (data, response) = try await URLSession.shared.data(from: try await signedURL(id))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            forgetSignedURL(id)
            throw Failure("GitHub's storage answered \((response as? HTTPURLResponse)?.statusCode ?? 0) for attachment \(id)")
        }
        return Asset(data: data, mimeType: http.mimeType ?? "application/octet-stream")
    }

    /// Where GitHub's upload URL redirects: a signed storage URL, which answers byte ranges.
    func signedURL(_ id: String) async throws -> URL {
        if let cached = signed[id], cached.expires > .now { return cached.url }
        var request = URLRequest(url: URL(string: "https://github.com/user-attachments/assets/\(id)")!)
        request.setValue("token \(try await currentToken())", forHTTPHeaderField: "Authorization")
        let (_, response) = try await URLSession.shared.data(for: request, delegate: StopAtRedirect())
        guard let http = response as? HTTPURLResponse, (300..<400).contains(http.statusCode),
              let location = http.value(forHTTPHeaderField: "Location"), let url = URL(string: location)
        else {
            token = nil
            throw Failure("GitHub answered \((response as? HTTPURLResponse)?.statusCode ?? 0) for attachment \(id)")
        }
        signed[id] = (url, Date.now.addingTimeInterval(Self.signedLifetime))
        return url
    }

    func forgetSignedURL(_ id: String) {
        signed[id] = nil
    }

    private func currentToken() async throws -> String {
        if let token { return token }
        let token = try await Shell.run(["gh", "auth", "token"]).trimmingCharacters(in: .whitespacesAndNewlines)
        self.token = token
        return token
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }
}

/// The redirect's Location is the answer, and following it would send the token to the storage host.
private final class StopAtRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

/// Serves `lgtm-asset://<id>` to the review's web view: images whole from memory, a video's byte ranges as they arrive.
@MainActor
final class GitHubAssetSchemeHandler: NSObject, WKURLSchemeHandler {
    private var loads: [ObjectIdentifier: SchemeLoad] = [:]

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let id = GitHubAssets.id(of: url) else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        let key = ObjectIdentifier(task)
        let load = SchemeLoad(task: task, onEnd: { [weak self] in self?.loads[key] = nil })
        loads[key] = load
        if let range = task.request.value(forHTTPHeaderField: "Range") {
            load.stream(id, range: range)
        } else {
            load.whole(id)
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        loads.removeValue(forKey: ObjectIdentifier(task))?.stop()
    }
}

/// One request from the web view; once WebKit stops it, answering it raises, so every answer checks `stopped`.
@MainActor
private final class SchemeLoad: NSObject, URLSessionDataDelegate {
    /// Its callbacks come on the main queue, in order, where the scheme task must be answered.
    private static let session = URLSession(configuration: .default, delegate: nil, delegateQueue: .main)
    private static let relayedHeaders = ["Content-Type", "Content-Length", "Content-Range", "Accept-Ranges"]

    private let task: any WKURLSchemeTask
    private let onEnd: () -> Void
    private var stopped = false
    private var fetch: Task<Void, Never>?
    private var transfer: URLSessionDataTask?
    private var id = ""

    init(task: any WKURLSchemeTask, onEnd: @escaping () -> Void) {
        self.task = task
        self.onEnd = onEnd
    }

    func whole(_ id: String) {
        fetch = Task {
            do {
                let asset = try await GitHubAssets.shared.asset(id)
                guard !stopped, let url = task.request.url else { return }
                let headers = ["Content-Type": asset.mimeType, "Content-Length": String(asset.data.count)]
                task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
                task.didReceive(asset.data)
                finish(nil)
            } catch {
                finish(error)
            }
        }
    }

    func stream(_ id: String, range: String) {
        self.id = id
        fetch = Task {
            do {
                var request = URLRequest(url: try await GitHubAssets.shared.signedURL(id))
                guard !stopped else { return }
                request.setValue(range, forHTTPHeaderField: "Range")
                let transfer = Self.session.dataTask(with: request)
                transfer.delegate = self
                self.transfer = transfer
                transfer.resume()
            } catch {
                finish(error)
            }
        }
    }

    func stop() {
        stopped = true
        fetch?.cancel()
        transfer?.cancel()
    }

    private func finish(_ error: Error?) {
        guard !stopped else { return }
        stopped = true
        if let error { task.didFailWithError(error) } else { task.didFinish() }
        onEnd()
    }

    nonisolated func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse
    ) async -> URLSession.ResponseDisposition {
        await relay(response) ? .allow : .cancel
    }

    private func relay(_ response: URLResponse) -> Bool {
        guard !stopped, let url = task.request.url, let http = response as? HTTPURLResponse else { return false }
        guard http.statusCode == 200 || http.statusCode == 206 else {
            let id = id
            Task { await GitHubAssets.shared.forgetSignedURL(id) }
            finish(GitHubAssets.Failure("GitHub's storage answered \(http.statusCode) for attachment \(id)"))
            return false
        }
        var headers: [String: String] = [:]
        for name in Self.relayedHeaders {
            if let value = http.value(forHTTPHeaderField: name) { headers[name] = value }
        }
        task.didReceive(HTTPURLResponse(url: url, statusCode: http.statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!)
        return true
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        MainActor.assumeIsolated {
            if !stopped { task.didReceive(data) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        MainActor.assumeIsolated { finish(error) }
    }
}
