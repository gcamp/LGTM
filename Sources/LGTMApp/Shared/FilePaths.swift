import Foundation

enum FilePaths {
    /// git prints resolved paths (/private/tmp), Claude Code's registry and transcripts may not.
    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }
}
