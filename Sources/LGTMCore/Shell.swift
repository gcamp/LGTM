import Foundation

/// Runs CLI tools (git, gh, claude). GUI apps don't inherit the login PATH, so it is set explicitly.
public enum Shell {
    public struct Failure: Error, CustomStringConvertible {
        public let command: String
        public let status: Int32
        public let stderr: String
        public var stdout = ""

        public init(command: String, status: Int32, stderr: String, stdout: String = "") {
            self.command = command
            self.status = status
            self.stderr = stderr
            self.stdout = stdout
        }

        /// Some tools (claude) print their errors on stdout.
        public var message: String {
            let text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? stdout.trimmingCharacters(in: .whitespacesAndNewlines) : text
        }

        public var description: String { "\(command) exited \(status): \(message)" }
    }

    public struct TimedOut: Error, CustomStringConvertible {
        public let command: String
        public let after: Duration

        public var description: String { "\(command) took longer than \(after.formatted(.units(allowed: [.minutes, .seconds], width: .wide)))" }
    }

    public enum Environment {
        case inherited
        /// Without the variables a Claude session sets, so a `claude` started from one isn't taken for its child.
        case withoutClaudeSession
    }

    /// The login shell's PATH, so git hooks find tools set up in rc files (nodenv's pnpm), then the usual tool dirs.
    public static let path = resolvePath()

    static let fallbackPath = ["\(NSHomeDirectory())/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]

    private static func resolvePath() -> String {
        var seen = Set<String>()
        return ((loginShellPath() ?? []) + fallbackPath).filter { !$0.isEmpty && seen.insert($0).inserted }
            .joined(separator: ":")
    }

    /// Runs an interactive login shell once to read its PATH; nil if it fails or takes over 5 seconds.
    static func loginShellPath() -> [String]? {
        let marker = "__LGTM_PATH__"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
        process.arguments = ["-ilc", "printf '\(marker)%s\(marker)' \"$PATH\""]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let out = Pipe()
        process.standardOutput = out
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        guard (try? process.run()) != nil else { return nil }
        guard exited.wait(timeout: .now() + 5) == .success else {
            process.terminate()
            return nil
        }
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let parts = output.components(separatedBy: marker)
        guard parts.count >= 3 else { return nil }
        return parts[1].split(separator: ":").map(String.init)
    }

    /// Past `timeout` the process is terminated, which throws `TimedOut`.
    /// A `gh` call fails with `GitHubRateLimit.Paused`, without running, while GitHub rate-limits its budget.
    @discardableResult
    public static func run(
        _ args: [String], in directory: String? = nil, stdin: String? = nil, environment kind: Environment = .inherited,
        timeout: Duration? = nil
    ) async throws -> String {
        let budgets = GitHubRateLimit.resources(of: args)
        guard !budgets.isEmpty else { return try await execute(args, in: directory, stdin: stdin, environment: kind, timeout: timeout) }
        try await GitHubRateLimit.shared.admit(budgets)
        Telemetry.noteRequest()
        do {
            let output = try await execute(args, in: directory, stdin: stdin, environment: kind, timeout: timeout)
            await GitHubRateLimit.shared.succeeded()
            return output
        } catch let failure as Failure {
            if let paused = await GitHubRateLimit.shared.pause(after: failure, resources: budgets) { throw paused }
            throw failure
        }
    }

    /// For tools that exit non-zero but still print a usable answer, like `gh pr checks` with a failing check.
    public static func runKeepingOutput(_ args: [String]) async throws -> String {
        do {
            return try await run(args)
        } catch let failure as Failure where !failure.stdout.isEmpty {
            return failure.stdout
        }
    }

    static func execute(
        _ args: [String], in directory: String? = nil, stdin: String? = nil, environment kind: Environment = .inherited,
        timeout: Duration? = nil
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
        let exit = ExitGate()
        process.terminationHandler = { _ in exit.open() }
        try process.run()
        let deadline = timeout.map { timeout in
            Task.detached {
                guard (try? await Task.sleep(for: timeout)) != nil else { return false }
                process.terminate()
                return true
            }
        }
        if let input, let stdin { feed(stdin, to: input.fileHandleForWriting) }
        // Drain both pipes while the process runs; reading only at exit deadlocks past the 64 KB pipe buffer.
        async let stdoutData = BlockingThread.run { out.fileHandleForReading.readDataToEndOfFile() }
        async let stderrData = BlockingThread.run { err.fileHandleForReading.readDataToEndOfFile() }
        let (stdout, stderr) = await (String(decoding: stdoutData, as: UTF8.self), String(decoding: stderrData, as: UTF8.self))
        await exit.wait()
        deadline?.cancel()
        if let timeout, await deadline?.value == true { throw TimedOut(command: args.first ?? "", after: timeout) }
        guard process.terminationStatus == 0 else {
            throw Failure(command: args.joined(separator: " "), status: process.terminationStatus, stderr: stderr, stdout: stdout)
        }
        return stdout
    }

    /// Writes beside the readers, since more than a pipe holds would block; a process that quit early must not kill the app
    /// with SIGPIPE.
    private static func feed(_ text: String, to handle: FileHandle) {
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
        Thread.detachNewThread {
            try? handle.write(contentsOf: Data(text.utf8))
            try? handle.close()
        }
    }

    /// `args` as one shell line for a dry run, each multi-line argument folded onto it.
    public static func displayLine(_ args: [String]) -> String {
        args.map(quoted).joined(separator: " ")
    }

    private static func quoted(_ arg: String) -> String {
        let flat = arg.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        guard flat.isEmpty || flat.contains(where: { " '\"#()$`&;|<>*?{}[]!".contains($0) }) else { return flat }
        return "'" + flat.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Resumes once the process has exited. Unlike an AsyncStream it ignores task cancellation: reading
/// `terminationStatus` before exit throws an Objective-C exception and aborts the app.
private final class ExitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var exited = false
    private var waiter: CheckedContinuation<Void, Never>?

    func open() {
        let waiter = lock.withLock {
            exited = true
            defer { self.waiter = nil }
            return self.waiter
        }
        waiter?.resume()
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadyExited = lock.withLock {
                if !exited { waiter = continuation }
                return exited
            }
            if alreadyExited { continuation.resume() }
        }
    }
}
