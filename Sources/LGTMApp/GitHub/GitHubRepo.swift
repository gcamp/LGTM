/// A repository named "owner/name".
enum GitHubRepo {
    static func split(_ repo: String) -> (owner: String, name: String)? {
        let parts = repo.split(separator: "/").map(String.init)
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    /// "owner/name" → "name".
    static func shortName(_ repo: String) -> String {
        repo.split(separator: "/").last.map(String.init) ?? repo
    }

    /// `gh`'s `-R <repo>`, or nothing to let it use the current directory's.
    static func flag(_ repo: String?) -> [String] {
        repo.map { ["-R", $0] } ?? []
    }
}
