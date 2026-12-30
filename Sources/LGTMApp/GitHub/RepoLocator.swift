import Foundation
import LGTMSync

/// Finds the local clone of a GitHub repo by scanning ~/Dev two levels deep; the mapping is cached in `repo_paths`.
enum RepoLocator {
    static let scanRoot = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Dev")

    /// Main checkout whose `origin` is `repo` ("owner/name"), or nil when there is none.
    static func clone(of repo: String, in db: Database = .shared) -> String? {
        let key = repo.lowercased()
        if let cached = cachedPaths(in: db)[key], originSlug(ofCheckout: cached) == key { return cached }
        return rescan(in: db)[key]
    }

    /// Every clone under ~/Dev, named as its remote spells it, with a scan for ones added since.
    static func checkouts(in db: Database = .shared) -> [Checkout] {
        rescan(in: db).compactMap { slug, path in
            guard let name = GitHubRemote.originRepo(ofCheckout: path), name.lowercased() == slug else { return nil }
            return Checkout(name: name, path: FilePaths.canonical(path))
        }
    }

    private static func rescan(in db: Database) -> [String: String] {
        var cache = cachedPaths(in: db)
        for (slug, path) in scan() {
            if let existing = cache[slug], originSlug(ofCheckout: existing) == slug { continue }
            cache[slug] = path
        }
        saveCache(cache, in: db)
        return cache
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

    /// origin's "owner/name", lowercased like the cache's keys.
    static func originSlug(ofCheckout path: String) -> String? {
        GitHubRemote.originRepo(ofCheckout: path)?.lowercased()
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
