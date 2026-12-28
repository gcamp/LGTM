import Foundation

/// The GitHub repo a checkout's `origin` points at, casing kept as the remote spells it.
public enum GitHubRemote {
    /// "Owner/Name" from a GitHub remote URL in any of its ssh/https forms.
    public static func repo(fromURL url: String) -> String? {
        var string = url.trimmingCharacters(in: .whitespaces)
        guard let host = string.range(of: "github.com") else { return nil }
        string = String(string[host.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: ":/"))
        if string.hasSuffix(".git") { string.removeLast(4) }
        let parts = string.split(separator: "/")
        guard parts.count >= 2 else { return nil }
        return "\(parts[0])/\(parts[1])"
    }

    /// Reads `origin`'s URL straight from .git/config so scanning doesn't spawn git per directory.
    public static func originRepo(ofCheckout path: String) -> String? {
        let config = URL(fileURLWithPath: path).appendingPathComponent(".git/config")
        guard let text = try? String(contentsOf: config, encoding: .utf8) else { return nil }
        var inOrigin = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inOrigin = line == "[remote \"origin\"]"
            } else if inOrigin, line.hasPrefix("url"), let equals = line.firstIndex(of: "=") {
                return repo(fromURL: String(line[line.index(after: equals)...]))
            }
        }
        return nil
    }

    /// "main", as `git clone` recorded origin's default branch; nil when it didn't.
    public static func defaultBranch(ofCheckout path: String) -> String? {
        let head = URL(fileURLWithPath: path).appendingPathComponent(".git/refs/remotes/origin/HEAD")
        let prefix = "ref: refs/remotes/origin/"
        guard let text = try? String(contentsOf: head, encoding: .utf8), text.hasPrefix(prefix) else { return nil }
        return text.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension LocalTrial {
    /// The repo of the trial's GitHub draft: the one recorded, else its checkout's origin.
    public var draftRepo: String? {
        draftPRRepo ?? GitHubRemote.originRepo(ofCheckout: repoPath)
    }
}
