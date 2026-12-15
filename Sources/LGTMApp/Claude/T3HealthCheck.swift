import Foundation

/// Whether T3 Code can run agent work: its CLI, and its server, which every thread command needs.
struct T3HealthReport: Equatable, Sendable {
    var version: String?
    var versionError: String?
    var server: URL?
    var checkedAt = Date.now

    var isHealthy: Bool { version != nil && server != nil }
}

enum T3HealthCheck {
    /// "0.1.16" from "t3 v0.1.16".
    static func version(from output: String) -> String? {
        output.firstMatch(of: /v?(\d+\.\d+[\w.-]*)/).map { String($0.1) }
    }

    @concurrent static func run() async -> T3HealthReport {
        var report = T3HealthReport(server: try? T3Server.origin())
        do {
            report.version = version(from: try await T3Threads.t3(["--version"]))
            if report.version == nil { report.versionError = "unexpected output" }
        } catch {
            report.versionError = error.userMessage
        }
        return report
    }
}
