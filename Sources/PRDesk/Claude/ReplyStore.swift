import CoreServices
import Foundation
import Observation

/// One line Claude appended to ~/.prdesk/replies/<target key>.jsonl; `comment` nil is an overall reply.
struct ClaudeReply: Hashable, Sendable {
    var comment: String?
    var body: String
    var commits: [String]
    var at: Date?

    private struct Line: Decodable {
        var comment: String?
        var body: String
        var commits: [String]?
        var at: String?
    }

    /// Lines that don't parse are skipped: Claude may be mid-append, or have written something malformed.
    static func parse(_ text: String) -> [ClaudeReply] {
        var replies: [ClaudeReply] = []
        let decoder = JSONDecoder()
        for line in text.split(whereSeparator: \.isNewline) {
            guard let reply = try? decoder.decode(Line.self, from: Data(line.utf8)) else { continue }
            let body = reply.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            let comment = reply.comment.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")) }
            replies.append(ClaudeReply(
                comment: comment?.isEmpty == false ? comment : nil, body: body, commits: reply.commits ?? [],
                at: reply.at.flatMap(parseDate)))
        }
        return replies
    }

    private static func parseDate(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ISO8601DateFormatter().date(from: string) ?? fractional.date(from: string)
    }
}

/// Mirrors ~/.prdesk/replies into `replies` and keeps it live with FSEvents.
@MainActor
@Observable
final class ReplyStore {
    /// Replies per review, keyed by `ReviewTarget.storageKey`.
    private(set) var replies: [String: [ClaudeReply]] = [:]
    /// Called with the replies that arrived since the last read; never for what was on disk at start.
    @ObservationIgnored var onNewReplies: (@MainActor (String, [ClaudeReply]) -> Void)?

    @ObservationIgnored private var stream: FSEventStreamRef?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    @ObservationIgnored private var hasLoaded = false

    func replies(for target: ReviewTarget) -> [ClaudeReply] {
        replies[target.storageKey] ?? []
    }

    func start() {
        guard stream == nil else { return }
        try? FileManager.default.createDirectory(at: PRDeskPaths.replies, withIntermediateDirectories: true)
        startEventStream()
        reload()
    }

    func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.reload()
        }
    }

    func reload() {
        let loaded = Self.loadAll()
        if hasLoaded {
            for (key, list) in loaded where list.count > (replies[key]?.count ?? 0) {
                onNewReplies?(key, Array(list.dropFirst(replies[key]?.count ?? 0)))
            }
        }
        hasLoaded = true
        if loaded != replies { replies = loaded }
    }

    nonisolated static func loadAll() -> [String: [ClaudeReply]] {
        let files = (try? FileManager.default.contentsOfDirectory(at: PRDeskPaths.replies, includingPropertiesForKeys: nil)) ?? []
        var loaded: [String: [ClaudeReply]] = [:]
        for file in files where file.pathExtension == "jsonl" {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let list = ClaudeReply.parse(text)
            if !list.isEmpty { loaded[file.deletingPathExtension().lastPathComponent] = list }
        }
        return loaded
    }

    private func startEventStream() {
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let store = Unmanaged<ReplyStore>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { store.scheduleReload() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [PRDeskPaths.replies.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags)
        else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }
}
