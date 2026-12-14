import Foundation
import LGTMCore

/// Files attached to a comment, uploaded the way `gh pr comment --attach` does, and GitHub's own preview of markdown.
enum Attachments {
    struct Kind: Equatable {
        var contentType: String
        var maxBytes: Int
        var isVideo: Bool { contentType.hasPrefix("video/") }
    }

    /// What GitHub accepts, by extension, with gh's size limits.
    static func kind(of name: String) -> Kind? {
        let image = 10 * 1024 * 1024, video = 100 * 1024 * 1024
        switch (name as NSString).pathExtension.lowercased() {
        case "png": return Kind(contentType: "image/png", maxBytes: image)
        case "jpg", "jpeg": return Kind(contentType: "image/jpeg", maxBytes: image)
        case "gif": return Kind(contentType: "image/gif", maxBytes: image)
        case "webp": return Kind(contentType: "image/webp", maxBytes: image)
        case "svg": return Kind(contentType: "image/svg+xml", maxBytes: image)
        case "mp4": return Kind(contentType: "video/mp4", maxBytes: video)
        case "mov": return Kind(contentType: "video/quicktime", maxBytes: video)
        case "webm": return Kind(contentType: "video/webm", maxBytes: video)
        default: return nil
        }
    }

    /// The markdown that shows an uploaded file: an image with its name as alt text, a video as its bare URL.
    static func markdown(name: String, url: String, kind: Kind) -> String {
        if kind.isVideo { return url }
        let alt = ((name as NSString).deletingPathExtension).replacingOccurrences(of: ".", with: " ")
        let escaped = alt.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
        return "![\(escaped)](\(url))"
    }

    /// Uploads to the repo's user attachments and returns the markdown to insert.
    @concurrent static func upload(_ data: Data, name: String, repo: String) async throws -> String {
        guard let kind = kind(of: name) else { throw Failure("\(name): GitHub accepts png, jpg, gif, webp, svg, mp4, mov and webm") }
        guard !data.isEmpty else { throw Failure("\(name) is empty") }
        guard data.count <= kind.maxBytes else {
            throw Failure("\(name): \(kind.isVideo ? "videos" : "images") must be at most \(kind.maxBytes / 1024 / 1024) MB")
        }
        let repositoryId = try await repositoryId(repo)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("lgtm-upload-\(UUID().uuidString)")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var query = URLComponents(string: "https://uploads.github.com/user-attachments/assets")!
        query.queryItems = [
            URLQueryItem(name: "name", value: name), URLQueryItem(name: "content_type", value: kind.contentType),
            URLQueryItem(name: "repository_id", value: String(repositoryId)),
        ]
        do {
            let url = try await Shell.run([
                "gh", "api", "--method", "POST", query.url!.absoluteString, "--input", file.path,
                "-H", "Content-Type: application/octet-stream", "--jq", ".url",
            ]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard url.hasPrefix("https://") else { throw Failure("GitHub returned no address for \(name)") }
            return markdown(name: name, url: url, kind: kind)
        } catch let failure as Shell.Failure where failure.stderr.contains("HTTP 404") {
            // The endpoint answers 404 rather than 403 when the token can't write.
            throw Failure("Attaching files needs write access to \(repo)")
        }
    }

    /// GitHub's rendering of a comment, with mentions and references resolved against the repo.
    @concurrent static func preview(_ text: String, repo: String) async throws -> String {
        try await Shell.run(["gh", "api", "markdown", "-f", "text=\(text)", "-f", "mode=gfm", "-f", "context=\(repo)"])
    }

    private static let ids = RepositoryIds()

    private static func repositoryId(_ repo: String) async throws -> Int {
        if let id = await ids.id(for: repo) { return id }
        let output = try await Shell.run(["gh", "api", "repos/\(repo)", "--jq", ".id"])
        guard let id = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw Failure("No id for \(repo)") }
        await ids.set(id, for: repo)
        return id
    }

    private actor RepositoryIds {
        private var byRepo: [String: Int] = [:]
        func id(for repo: String) -> Int? { byRepo[repo] }
        func set(_ id: Int, for repo: String) { byRepo[repo] = id }
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }
}
