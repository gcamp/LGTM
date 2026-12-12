import Foundation

/// Finds the local clone of a GitHub repo by scanning ~/Dev two levels deep; the mapping is cached in `repo_paths`.
enum RepoLocator {
    static let scanRoot = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Dev")

    /// Main checkout whose `origin` is `repo` ("owner/name"), or nil when there is none.
    static func clone(of repo: String, in db: Database = .shared) -> String? {
        let key = repo.lowercased()
        var cache = cachedPaths(in: db)
        if let cached = cache[key], originSlug(ofCheckout: cached) == key { return cached }

        for (slug, path) in scan() {
            if let existing = cache[slug], originSlug(ofCheckout: existing) == slug { continue }
            cache[slug] = path
        }
        saveCache(cache, in: db)
        return cache[key]
    }

    static func cachedPaths(in db: Database = .shared) -> [String: String] {
        var cache: [String: String] = [:]
        for row in (try? db.query("SELECT repo, path FROM repo_paths")) ?? [] {
            guard let repo = row.string("repo"), let path = row.string("path") else { continue }
            cache[repo] = path
        }
        return cache
    }

    private static func saveCache(_ cache: [String: String], in db: Database) {
        try? db.transaction {
            try db.execute("DELETE FROM repo_paths")
            for (repo, path) in cache { try db.execute("INSERT INTO repo_paths (repo, path) VALUES (?, ?)", repo, path) }
        }
    }

    /// "owner/name" (lowercased) from a GitHub remote URL in any of its ssh/https forms.
    static func slug(fromRemoteURL url: String) -> String? {
        var string = url.trimmingCharacters(in: .whitespaces)
        guard let host = string.range(of: "github.com") else { return nil }
        string = String(string[host.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ":/"))
        if string.hasSuffix(".git") { string.removeLast(4) }
        let parts = string.split(separator: "/")
        guard parts.count >= 2 else { return nil }
        return "\(parts[0])/\(parts[1])".lowercased()
    }

    /// Reads `origin`'s URL straight from .git/config so scanning doesn't spawn git per directory.
    static func originSlug(ofCheckout path: String) -> String? {
        let config = URL(fileURLWithPath: path).appendingPathComponent(".git/config")
        guard let text = try? String(contentsOf: config, encoding: .utf8) else { return nil }
        var inOrigin = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inOrigin = line == "[remote \"origin\"]"
            } else if inOrigin, line.hasPrefix("url"), let equals = line.firstIndex(of: "=") {
                return slug(fromRemoteURL: String(line[line.index(after: equals)...]))
            }
        }
        return nil
    }

    /// Main checkouts (a .git directory, not a worktree's .git file) at depth 1 and 2, shallowest first.
    private static func scan() -> [(String, String)] {
        var found: [(String, String)] = []
        for level1 in subdirectories(of: scanRoot) {
            if let slug = originSlug(ofCheckout: level1.path) {
                found.append((slug, level1.path))
                continue
            }
            for level2 in subdirectories(of: level1) {
                if let slug = originSlug(ofCheckout: level2.path) { found.append((slug, level2.path)) }
            }
        }
        var seen: Set<String> = []
        return found.filter { seen.insert($0.0).inserted }
    }

    private static func subdirectories(of url: URL) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey]
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        return entries.filter { (try? $0.resourceValues(forKeys: Set(keys)).isDirectory) == true }
    }
}
