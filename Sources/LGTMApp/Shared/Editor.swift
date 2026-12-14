import AppKit

/// Opens a file at a line in the user's code editor: the one that opens the file by default when it is a known editor,
/// else the first known editor installed, else the file's default app without the line.
enum Editor {
    private struct Known {
        var bundleId: String
        var scheme: String?     // "<scheme>://file/<path>:<line>"; nil for Xcode, which takes `xed -l`
    }

    private static let known = [
        Known(bundleId: "com.todesktop.230313mzl4w4u92", scheme: "cursor"),
        Known(bundleId: "com.microsoft.VSCode", scheme: "vscode"),
        Known(bundleId: "dev.zed.Zed", scheme: "zed"),
        Known(bundleId: "com.exafunction.windsurf", scheme: "windsurf"),
        Known(bundleId: "com.apple.dt.Xcode", scheme: nil),
    ]

    static func open(_ path: String, line: Int?) {
        let file = URL(fileURLWithPath: path)
        let defaultId = NSWorkspace.shared.urlForApplication(toOpen: file).flatMap { Bundle(url: $0)?.bundleIdentifier }
        let editor = known.first { $0.bundleId == defaultId }
            ?? known.first { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.bundleId) != nil }
        guard let editor, let line else {
            NSWorkspace.shared.open(file)
            return
        }
        if let scheme = editor.scheme, let url = URL(string: "\(scheme)://file\(file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path):\(line)") {
            NSWorkspace.shared.open(url)
        } else {
            Task { _ = try? await Shell.run(["/usr/bin/xed", "-l", "\(line)", file.path]) }
        }
    }
}
