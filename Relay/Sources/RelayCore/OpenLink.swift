import HTTPTypes
import Hummingbird

/// A web link to something in LGTM: `/open/trial/<id>` stands for `lgtm://trial/<id>`.
struct OpenLink {
    /// Where LGTM on the Mac serves its links (`DeepLink.port`).
    static let macBase = "http://127.0.0.1:47817/"
    /// Still percent-encoded, and only characters that are safe as is in HTML and in a header.
    let target: String

    init?(path: String) {
        let prefix = "/open/"
        guard path.hasPrefix(prefix), path.utf8.count <= 500 else { return nil }
        let target = path.dropFirst(prefix.count)
        guard !target.isEmpty, !target.hasPrefix("/"), target.unicodeScalars.allSatisfy(Self.isSafe) else { return nil }
        self.target = String(target)
    }

    private static func isSafe(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && (scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || "/%._~-".unicodeScalars.contains(scalar))
    }

    /// Safari on the Mac asks before every `lgtm://` link, but not before the app's own loopback link.
    func response(userAgent: String) -> Response {
        if userAgent.contains("Macintosh") {
            return Response(status: .found, headers: [.location: Self.macBase + target, .cacheControl: "no-store"])
        }
        return Response(
            status: .ok, headers: [.contentType: "text/html; charset=utf-8", .cacheControl: "no-store"],
            body: .init(byteBuffer: ByteBuffer(string: page)))
    }

    /// Opens the app at once where the browser allows it; the button is for in-app browsers that want a tap.
    private var page: String {
        """
        <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>LGTM</title>
        <style>:root{color-scheme:light dark}body{font:17px -apple-system,sans-serif;display:grid;place-items:center;height:80vh}\
        a{padding:14px 28px;border-radius:12px;background:#0a66d8;color:#fff;text-decoration:none}</style>
        <a id="open" href="lgtm://\(target)">Open in LGTM</a>
        <script>location.href = document.getElementById("open").href</script>
        """
    }
}
