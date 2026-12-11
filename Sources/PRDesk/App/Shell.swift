import Foundation

/// Runs CLI tools (git, gh, claude). GUI apps don't inherit the login PATH, so it is set explicitly.
enum Shell {
    struct Failure: Error, CustomStringConvertible {
        let command: String
        let status: Int32
        let stderr: String
        var stdout = ""

        /// Some tools (claude) print their errors on stdout.
        var message: String {
            let text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? stdout.trimmingCharacters(in: .whitespacesAndNewlines) : text
        }

        var description: String { "\(command) exited \(status): \(message)" }
    }

    enum Environment {
        case inherited
        /// Without the variables a Claude session sets, so a `claude` started from one isn't taken for its child.
        case withoutClaudeSession
    }

    static let path = [
        "\(NSHomeDirectory())/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
    ].joined(separator: ":")

    @discardableResult
    static func run(
        _ args: [String], in directory: String? = nil, stdin: String? = nil, environment kind: Environment = .inherited
    ) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = args
        var environment = ProcessInfo.processInfo.environment
        if kind == .withoutClaudeSession {
            environment = environment.filter { !$0.key.hasPrefix("CLAUDE") && $0.key != "AI_AGENT" }
        }
        environment["PATH"] = path
        process.environment = environment
        if let directory { process.currentDirectoryURL = URL(fileURLWithPath: directory) }

        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        let input = stdin.map { _ in Pipe() }
        if let input { process.standardInput = input }

        // waitUntilExit() off the main thread can miss the exit and hang; the handler can't.
        let (exited, exitContinuation) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in exitContinuation.finish() }
        try process.run()
        if let input, let stdin {
            input.fileHandleForWriting.write(Data(stdin.utf8))
            try input.fileHandleForWriting.close()
        }
        // Drain both pipes while the process runs; reading only at exit deadlocks past the 64 KB pipe buffer.
        async let stdoutData = Task.detached { out.fileHandleForReading.readDataToEndOfFile() }.value
        async let stderrData = Task.detached { err.fileHandleForReading.readDataToEndOfFile() }.value
        let (stdout, stderr) = await (String(decoding: stdoutData, as: UTF8.self), String(decoding: stderrData, as: UTF8.self))
        for await _ in exited {}
        guard process.terminationStatus == 0 else {
            throw Failure(command: args.joined(separator: " "), status: process.terminationStatus, stderr: stderr, stdout: stdout)
        }
        return stdout
    }
}
