import Foundation
import LGTMCore
import WebKit

/// GitHub's user attachments, fetched with gh's token: the signed URLs in `bodyHTML` expire five minutes after the fetch.
actor GitHubAssets {
    static let shared = GitHubAssets()
    static let scheme = "lgtm-asset"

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
    private var token: String?

    /// The attachment's id from `lgtm-asset://<id>`, which the page writes for every GitHub attachment it shows.
    nonisolated static func id(of url: URL) -> String? {
        guard url.scheme == scheme, let host = url.host(), let id = UUID(uuidString: host) else { return nil }
        return id.uuidString.lowercased()
    }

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
        let token = try await currentToken()
        var request = URLRequest(url: URL(string: "https://github.com/user-attachments/assets/\(id)")!)
        request.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request, delegate: DropAuthorizationOnRedirect())
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            self.token = nil
            throw Failure("GitHub answered \((response as? HTTPURLResponse)?.statusCode ?? 0) for attachment \(id)")
        }
        return Asset(data: data, mimeType: http.mimeType ?? "application/octet-stream")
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

/// GitHub redirects to a signed S3 URL, which must not see the token.
private final class DropAuthorizationOnRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        var request = request
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        return request
    }
}

/// Serves `lgtm-asset://<id>` to the review's web view.
@MainActor
final class GitHubAssetSchemeHandler: NSObject, WKURLSchemeHandler {
    private var loads: [ObjectIdentifier: Task<Void, Never>] = [:]

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let id = GitHubAssets.id(of: url) else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        let key = ObjectIdentifier(task)
        loads[key] = Task {
            defer { loads[key] = nil }
            do {
                let asset = try await GitHubAssets.shared.asset(id)
                // WebKit raises if a stopped task is answered.
                guard !Task.isCancelled else { return }
                task.didReceive(URLResponse(
                    url: url, mimeType: asset.mimeType, expectedContentLength: asset.data.count, textEncodingName: nil))
                task.didReceive(asset.data)
                task.didFinish()
            } catch {
                guard !Task.isCancelled else { return }
                task.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        loads.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }
}
