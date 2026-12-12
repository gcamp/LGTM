import Foundation
import Observation

/// Whether live delivery still works, judged from the session registry alone: nothing is sent to any session.
enum LiveDeliveryHealth: Equatable, Sendable {
    case ok(protocolVersion: Int, sessions: Int)
    case noSessions
    case protocolChanged(found: Int, expected: Int)
    case formatChanged(missing: [String])
    case noMessagingKeys

    var isHealthy: Bool {
        switch self {
        case .ok, .noSessions: true
        default: false
        }
    }

    var summary: String {
        switch self {
        case .ok(let version, let sessions):
            "OK — protocol \(version), \(sessions == 1 ? "1 live session" : "\(sessions) live sessions")"
        case .noSessions:
            "No live sessions to check"
        case .protocolChanged(let found, let expected):
            "Protocol changed (found \(found), expected \(expected)) — reviews fall back to background sessions or the clipboard"
        case .formatChanged(let missing):
            "Session registry changed (no \(missing.joined(separator: ", "))) — reviews fall back to background sessions or the clipboard"
        case .noMessagingKeys:
            "No messaging keys beside the session registry — reviews fall back to background sessions or the clipboard"
        }
    }
}

/// Whether `claude agents --json --all`, which follows background sessions, still parses.
enum BackgroundSessionsHealth: Equatable, Sendable {
    case ok(sessions: Int)
    case failed(String)

    var isHealthy: Bool { if case .ok = self { true } else { false } }

    var summary: String {
        switch self {
        case .ok(let sessions): "OK — \(sessions == 1 ? "1 session" : "\(sessions) sessions") listed"
        case .failed(let reason): "Broken — \(reason)"
        }
    }
}

struct ClaudeHealthReport: Equatable, Sendable {
    var version: String?            // nil when `claude --version` failed
    var versionError: String? = nil
    var live: LiveDeliveryHealth
    var background: BackgroundSessionsHealth
    var checkedAt = Date.now

    var isHealthy: Bool { version != nil && live.isHealthy && background.isHealthy }

    /// One line for the delivery banner and the notification, nil while everything works.
    var warning: String? {
        let claude = version.map { "Claude Code \($0)" } ?? "Claude Code"
        if version == nil { return "\(claude) wasn't found: reviews can only go to the clipboard." }
        if !live.isHealthy { return "\(claude) changed how live sessions are reached: \(live.summary)." }
        if !background.isHealthy { return "\(claude) changed claude agents: background sessions can't be followed." }
        return nil
    }
}

/// Read-only checks of the undocumented Claude Code internals live delivery and background sessions rely on.
enum ClaudeHealthCheck {
    /// Registry fields `LiveSessionRegistry` and `PeerMessenger` read, and whether each is a number.
    static let registryFields: [(name: String, isNumber: Bool)] = [
        ("pid", true), ("sessionId", false), ("cwd", false), ("peerProtocol", true), ("messagingSocketPath", false),
    ]

    /// The fields an entry lacks, or has with another type; the whole entry when it isn't a JSON object.
    static func missingFields(in entry: Data) -> [String] {
        guard let object = (try? JSONSerialization.jsonObject(with: entry)) as? [String: Any] else { return ["a JSON object"] }
        return registryFields.filter { field in
            field.isNumber ? !(object[field.name] is NSNumber) : !(object[field.name] is String)
        }.map(\.name)
    }

    /// `entries` are the registry files of running sessions; `keyedPids` those with a messaging key file beside them.
    static func liveDelivery(_ entries: [Data], keyedPids: Set<Int32>) -> LiveDeliveryHealth {
        guard !entries.isEmpty else { return .noSessions }
        var missing: [String] = []
        for name in entries.flatMap(missingFields) where !missing.contains(name) { missing.append(name) }
        if !missing.isEmpty { return .formatChanged(missing: missing) }
        let sessions = entries.compactMap { try? JSONDecoder().decode(LiveSession.self, from: $0) }
        let expected = LiveSessionRegistry.supportedProtocol
        if let other = sessions.compactMap(\.peerProtocol).first(where: { $0 != expected }) {
            return .protocolChanged(found: other, expected: expected)
        }
        guard sessions.contains(where: { keyedPids.contains($0.pid) }) else { return .noMessagingKeys }
        return .ok(protocolVersion: expected, sessions: sessions.count)
    }

    static func backgroundSessions(_ output: String) -> BackgroundSessionsHealth {
        guard let entries = try? JSONDecoder().decode([AgentEntry].self, from: Data(output.utf8)) else {
            return .failed("claude agents --json --all no longer prints a JSON list")
        }
        if !entries.isEmpty && !entries.contains(where: { $0.sessionId != nil }) {
            return .failed("its entries have no sessionId")
        }
        return .ok(sessions: entries.count)
    }

    /// "2.1.346" from "2.1.346 (Claude Code)".
    static func version(from output: String) -> String? {
        let first = output.split(whereSeparator: \.isWhitespace).first.map(String.init)
        guard let first, first.first?.isNumber == true else { return nil }
        return first
    }

    @concurrent static func installedVersion() async throws -> String {
        let output = try await Shell.run(["claude", "--version"], environment: .withoutClaudeSession)
        guard let version = version(from: output) else {
            throw Shell.Failure(command: "claude --version", status: 0, stderr: "unexpected output: \(output.prefix(100))")
        }
        return version
    }

    @concurrent static func run() async -> ClaudeHealthReport {
        let registry = runningRegistry()
        var report = ClaudeHealthReport(
            live: liveDelivery(registry.entries, keyedPids: registry.keyed), background: .failed("not checked"))
        do {
            report.version = try await installedVersion()
        } catch {
            report.versionError = message(of: error)
        }
        do {
            report.background = backgroundSessions(
                try await Shell.run(["claude", "agents", "--json", "--all"], environment: .withoutClaudeSession))
        } catch {
            report.background = .failed(message(of: error))
        }
        return report
    }

    private static func message(of error: Error) -> String {
        String(((error as? Shell.Failure)?.message ?? error.localizedDescription).prefix(200))
    }

    /// The registry files of running sessions, named <pid>.json, and the pids with a <pid>.<hash>.key beside them.
    private static func runningRegistry() -> (entries: [Data], keyed: Set<Int32>) {
        let directory = LiveSessionRegistry.directory
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var entries: [Data] = []
        var running: Set<Int32> = []
        for file in files where file.pathExtension == "json" {
            guard let pid = Int32(file.deletingPathExtension().lastPathComponent), LiveSessionRegistry.isRunning(pid),
                  let data = try? Data(contentsOf: file)
            else { continue }
            entries.append(data)
            running.insert(pid)
        }
        var keyed: Set<Int32> = []
        for file in files where file.pathExtension == "key" {
            if let pid = file.lastPathComponent.split(separator: ".").first.flatMap({ Int32($0) }), running.contains(pid) {
                keyed.insert(pid)
            }
        }
        return (entries, keyed)
    }
}

/// Checks at launch and whenever `claude --version` changes; warns once per Claude version when something broke.
@MainActor
@Observable
final class ClaudeHealthMonitor {
    static let lastVersionKey = "claudeHealth.lastVersion"
    static let notifiedVersionKey = "claudeHealth.notifiedVersion"
    static let versionPollInterval: Duration = .seconds(30 * 60)

    private(set) var report: ClaudeHealthReport?
    private(set) var isChecking = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    init(report: ClaudeHealthReport? = nil) {
        self.report = report
    }

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            await self?.check()
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.versionPollInterval)
                await self?.checkIfVersionChanged()
            }
        }
    }

    func check() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        let report = await ClaudeHealthCheck.run()
        self.report = report
        UserDefaults.standard.set(report.version, forKey: Self.lastVersionKey)
        notifyIfBroken(report)
    }

    private func checkIfVersionChanged() async {
        let version = try? await ClaudeHealthCheck.installedVersion()
        if version != UserDefaults.standard.string(forKey: Self.lastVersionKey) { await check() }
    }

    private func notifyIfBroken(_ report: ClaudeHealthReport) {
        let key = report.version ?? "missing"
        guard let warning = report.warning, Preferences.isEnabled(.claudeCode),
              UserDefaults.standard.string(forKey: Self.notifiedVersionKey) != key
        else { return }
        UserDefaults.standard.set(key, forKey: Self.notifiedVersionKey)
        Notifier.post(title: "Claude Code changed", body: warning, url: nil, kind: .claudeCode)
    }
}
