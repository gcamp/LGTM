import Foundation

/// Builds a Web/ page with its stylesheets and scripts inlined, since `loadHTMLString` has no base URL to load them from.
public enum WebPage {
    /// `read` returns a file of the Web folder by name, nil when it is missing.
    public static func assemble(_ name: String, read: (String) -> String?) -> String? {
        guard let page = read(name) else { return nil }
        return page
            .replacing(/<link rel="stylesheet" href="(?<name>[\w.-]+)">/) { "<style>\n\(read(String($0.name)) ?? "")</style>" }
            .replacing(/<script src="(?<name>[\w.-]+)"><\/script>/) { "<script>\n\(read(String($0.name)) ?? "")</script>" }
    }

    /// A page from a Web folder on disk, as the iPhone app bundles it.
    public static func assemble(_ name: String, in folder: URL) -> String? {
        assemble(name) { file in try? String(contentsOf: folder.appending(path: file), encoding: .utf8) }
    }
}
