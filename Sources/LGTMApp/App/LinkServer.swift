import AppKit
import Network

/// Serves `DeepLink.webURL` on loopback, so a click in a chat app that only opens web links still reaches the app.
final class LinkServer: Sendable {
    private let listener: NWListener?
    private let queue = DispatchQueue(label: "LinkServer")

    init(onOpen: @escaping @MainActor @Sendable (DeepLink) -> Void) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: DeepLink.port)!)
        parameters.allowLocalEndpointReuse = true
        listener = try? NWListener(using: parameters)
        listener?.newConnectionHandler = { [queue] connection in
            connection.start(queue: queue)
            Self.receive(on: connection, buffer: Data(), onOpen: onOpen)
        }
    }

    func start() {
        listener?.start(queue: queue)
    }

    private static func receive(on connection: NWConnection, buffer: Data, onOpen: @escaping @MainActor @Sendable (DeepLink) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, isComplete, error in
            let buffer = buffer + (data ?? Data())
            guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete || error != nil || buffer.count > 65_536 { connection.cancel() } else {
                    receive(on: connection, buffer: buffer, onOpen: onOpen)
                }
                return
            }
            let link = String(data: buffer[..<end.lowerBound], encoding: .utf8).flatMap(DeepLink.init(httpRequest:))
            if let link {
                Task { @MainActor in
                    onOpen(link)
                    BrowserFocus.reclaim()
                }
            }
            respond(on: connection, opened: link != nil)
        }
    }

    private static func respond(on connection: NWConnection, opened: Bool) {
        let (status, message) = opened ? ("200 OK", "Opened in LGTM. You can close this tab.") : ("404 Not Found", "LGTM has no such link.")
        let body = """
            <!doctype html><meta charset="utf-8"><title>LGTM</title>
            <style>body{font:15px -apple-system,sans-serif;display:grid;place-items:center;height:90vh;color:#555}\
            @media(prefers-color-scheme:dark){body{background:#1e1e1e;color:#bbb}}</style>
            <p>\(message)</p><script>window.close()</script>
            """
        let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// The browser takes the front as it loads the link, so the app takes it back. Cooperative `activate()` loses to it.
@MainActor private enum BrowserFocus {
    static func reclaim() {
        for delay in [0.0, 0.3, 0.8] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard NSWorkspace.shared.frontmostApplication != .current else { return }
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }
}
