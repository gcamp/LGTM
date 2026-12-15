import Foundation

/// The bundled Web/ pages and the files they link.
enum WebResources {
    /// `name` with its stylesheets and scripts inlined, since `loadHTMLString` has no base URL to load them from.
    static func page(_ name: String) -> String? {
        guard let page = text(name) else { return nil }
        return page
            .replacing(/<link rel="stylesheet" href="(?<name>[\w.-]+)">/) { "<style>\n\(text(String($0.name)) ?? "")</style>" }
            .replacing(/<script src="(?<name>[\w.-]+)"><\/script>/) { "<script>\n\(text(String($0.name)) ?? "")</script>" }
    }

    static func text(_ name: String) -> String? {
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Web") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}
