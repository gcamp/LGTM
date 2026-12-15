import Foundation

/// The one switch for debug runs on the real account: every write to GitHub prints its command instead of running it.
@MainActor
enum GitHubWrites {
    static var dryRun = false

    /// Prints a write that a dry run skipped, in the one format every caller shares.
    nonisolated static func printSkipped(_ args: [String], stdin: String? = nil, in directory: String? = nil) {
        let input = stdin.map { " <<< \($0)" } ?? ""
        let place = directory.map { " (in \($0))" } ?? ""
        print("dry run: \(Shell.displayLine(args))\(input)\(place)")
    }
}
