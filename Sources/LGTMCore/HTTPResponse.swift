import Foundation

/// `gh api -i` output: status line, headers, blank line, body.
public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [String: String]   // lowercased names
    public var body: Substring

    /// gh ends the status line with LF and headers with CRLF, which Swift reads as a single Character.
    public static func parse(_ text: String) -> HTTPResponse? {
        let ends = ["\r\n\r\n", "\n\n", "\n\r\n"].compactMap { text.range(of: $0, options: .literal) }
        let end = ends.min { $0.lowerBound < $1.lowerBound }
        let head = end.map { text[..<$0.lowerBound] } ?? text[...]
        let lines = head.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard let statusLine = lines.first else { return nil }
        let parts = statusLine.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let status = Int(parts[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return HTTPResponse(status: status, headers: headers, body: end.map { text[$0.upperBound...] } ?? "")
    }

    /// The `gh api` path of the Link header's next page, e.g. "notifications?page=2".
    public static func nextPagePath(_ link: String?) -> String? {
        guard let link else { return nil }
        for entry in link.split(separator: ",") where entry.contains(#"rel="next""#) {
            guard let start = entry.firstIndex(of: "<"), let end = entry.firstIndex(of: ">"), start < end else { continue }
            let url = entry[entry.index(after: start)..<end]
            let prefix = "https://api.github.com/"
            return url.hasPrefix(prefix) ? String(url.dropFirst(prefix.count)) : String(url)
        }
        return nil
    }
}
