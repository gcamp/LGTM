import Foundation

/// Which Claude session made each PR and what each session is called, read from every transcript in ~/.claude/projects.
struct SessionIndex: Sendable, Equatable {
    /// "owner/name#n" → the session whose transcript first links the PR (Claude Code logs a `pr-link` when it opens one).
    var creatorByPullRequest: [String: String] = [:]
    /// Branch → the earliest session that worked on it, for PRs no transcript links.
    var sessionByBranch: [String: String] = [:]
    /// Session → its title (`/rename`, or the one Claude Code generated).
    var titles: [String: String] = [:]

    /// Branches every repo shares, which say nothing about which session made a PR.
    static let sharedBranches: Set<String> = ["main", "master", "develop", "HEAD"]

    func creator(of pr: RemotePR) -> String? {
        if let session = creatorByPullRequest[pr.draftKey] { return session }
        return Self.sharedBranches.contains(pr.headRef) ? nil : sessionByBranch[pr.headRef]
    }
}

/// What one transcript file says; subagent transcripts count for the session that spawned them.
struct TranscriptFacts: Codable, Sendable, Equatable {
    struct PullRequestLink: Codable, Sendable, Equatable {
        var key: String
        var sessionId: String
        var at: String          // ISO-8601, so plain string order is time order
    }

    var sessionId: String
    var created: Date
    var links: [PullRequestLink] = []
    var branches: Set<String> = []
    var title: String?
}

/// Scans transcripts once and rescans only the files that changed since, across launches too.
actor SessionIndexer {
    static let shared = SessionIndexer()

    private struct Entry: Codable {
        var modified: Date
        var size: Int
        var facts: TranscriptFacts
    }

    /// Transcript path → what it said; read from the launch cache on first use, since a full scan takes seconds.
    private var cache: [String: Entry]?
    private var merged: SessionIndex?

    /// The index from the last scan, scanning only if there was none; for lookups too frequent to rescan for.
    func latest() -> SessionIndex { merged ?? index() }

    func index() -> SessionIndex {
        var cache = self.cache ?? LaunchCache.load([String: Entry].self, from: LaunchCache.transcriptFacts) ?? [:]
        var seen: Set<String> = []
        var changed = false
        for (file, modified, created, size) in Self.transcriptFiles() {
            seen.insert(file.path)
            if let entry = cache[file.path], entry.modified == modified, entry.size == size { continue }
            guard let facts = Self.facts(of: file, created: created) else { continue }
            cache[file.path] = Entry(modified: modified, size: size, facts: facts)
            changed = true
        }
        let live = cache.filter { seen.contains($0.key) }
        if changed || live.count != cache.count { LaunchCache.save(live, as: LaunchCache.transcriptFacts) }
        self.cache = live
        let index = Self.merge(live.values.map(\.facts))
        merged = index
        return index
    }

    /// The earliest link wins: later sessions that touch a PR are follow-ups, not its creator.
    static func merge(_ all: [TranscriptFacts]) -> SessionIndex {
        var index = SessionIndex()
        var firstLink: [String: String] = [:]
        var branchCreated: [String: Date] = [:]
        for facts in all {
            for link in facts.links where firstLink[link.key].map({ link.at < $0 }) ?? true {
                firstLink[link.key] = link.at
                index.creatorByPullRequest[link.key] = link.sessionId
            }
            for branch in facts.branches where branchCreated[branch].map({ facts.created < $0 }) ?? true {
                branchCreated[branch] = facts.created
                index.sessionByBranch[branch] = facts.sessionId
            }
            if let title = facts.title { index.titles[facts.sessionId] = title }
        }
        return index
    }

    /// Main transcripts `<project>/<session>.jsonl` and subagent ones `<project>/<session>/subagents/*.jsonl`.
    private static func transcriptFiles() -> [(URL, Date, Date, Int)] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: SessionLocator.projectsDirectory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return [] }
        var files: [(URL, Date, Date, Int)] = []
        for case let file as URL in enumerator where file.pathExtension == "jsonl" {
            guard let values = try? file.resourceValues(forKeys: Set(keys)) else { continue }
            files.append((file, values.contentModificationDate ?? .distantPast, values.creationDate ?? .distantPast, values.fileSize ?? 0))
        }
        return files
    }

    private static func owningSession(of file: URL) -> String {
        let parent = file.deletingLastPathComponent()
        if parent.lastPathComponent == "subagents" { return parent.deletingLastPathComponent().lastPathComponent }
        return file.deletingPathExtension().lastPathComponent
    }

    static func facts(of file: URL, created: Date) -> TranscriptFacts? {
        guard let data = try? Data(contentsOf: file, options: .alwaysMapped) else { return nil }
        return facts(in: data, sessionId: owningSession(of: file), created: created)
    }

    static func facts(in data: Data, sessionId: String, created: Date) -> TranscriptFacts {
        var facts = TranscriptFacts(sessionId: sessionId, created: created)
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let scanner = ByteScanner(bytes: bytes)
            facts.branches = scanner.stringValues(after: "\"gitBranch\":\"")
            for line in scanner.lines(containing: "\"type\":\"pr-link\"") {
                guard let object = line, let link = pullRequestLink(object, sessionId: sessionId) else { continue }
                facts.links.append(link)
            }
            if let line = scanner.lines(containing: "\"type\":\"custom-title\"").last, let title = line?["customTitle"] as? String {
                facts.title = title
            }
        }
        return facts
    }

    private static func pullRequestLink(_ object: [String: Any], sessionId: String) -> TranscriptFacts.PullRequestLink? {
        guard let repo = object["prRepository"] as? String, let number = object["prNumber"] as? Int else { return nil }
        return TranscriptFacts.PullRequestLink(
            key: Project.pullRequestKey(repo: repo, number: number), sessionId: object["sessionId"] as? String ?? sessionId,
            at: object["timestamp"] as? String ?? "")
    }
}

/// memmem-based search over a mapped transcript; parsing every line as JSON would take minutes over ~/.claude.
private struct ByteScanner {
    let bytes: UnsafeRawBufferPointer

    /// Each distinct string value that follows `prefix`, up to the next quote.
    func stringValues(after prefix: String) -> Set<String> {
        var values: Set<String> = []
        var previous: Slice<UnsafeRawBufferPointer>?
        for start in occurrences(of: prefix) {
            let valueStart = start + prefix.utf8.count
            guard let end = bytes[valueStart...].firstIndex(of: UInt8(ascii: "\"")) else { break }
            let value = bytes[valueStart..<end]
            if let previous, previous.elementsEqual(value) { continue }
            previous = value
            values.insert(String(decoding: value, as: UTF8.self))
        }
        return values
    }

    /// The JSON object of every line containing `needle`; nil for a line that doesn't parse.
    func lines(containing needle: String) -> [[String: Any]?] {
        var result: [[String: Any]?] = []
        var nextAllowed = 0
        for match in occurrences(of: needle) where match >= nextAllowed {
            let newline = UInt8(ascii: "\n")
            let start = bytes[..<match].lastIndex(of: newline).map { $0 + 1 } ?? 0
            let end = bytes[match...].firstIndex(of: newline) ?? bytes.count
            nextAllowed = end
            let line = Data(bytes[start..<end])
            result.append((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])
        }
        return result
    }

    private func occurrences(of needle: String) -> [Int] {
        guard let base = bytes.baseAddress else { return [] }
        let pattern = Array(needle.utf8)
        var found: [Int] = []
        var offset = 0
        while offset < bytes.count {
            guard let hit = memmem(base + offset, bytes.count - offset, pattern, pattern.count) else { break }
            let position = base.distance(to: UnsafeRawPointer(hit))
            found.append(position)
            offset = position + pattern.count
        }
        return found
    }
}

extension SessionLocator {
    /// The session's first typed prompt, for naming a project when it has no title.
    static func firstPrompt(of sessionId: String) -> String? {
        guard let transcript = transcript(of: sessionId), let handle = try? FileHandle(forReadingFrom: transcript) else { return nil }
        defer { try? handle.close() }
        // The first prompt is near the top; don't read a whole long transcript for it.
        guard let head = try? handle.read(upToCount: 2_000_000) else { return nil }
        for line in head.split(separator: UInt8(ascii: "\n")) {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  object["type"] as? String == "user", object["isMeta"] as? Bool != true,
                  let message = object["message"] as? [String: Any]
            else { continue }
            if let text = promptText(message["content"]) { return text }
        }
        return nil
    }

    private static func promptText(_ content: Any?) -> String? {
        if let text = content as? String { return isTyped(text) ? text : nil }
        for block in content as? [[String: Any]] ?? [] where block["type"] as? String == "text" {
            if let text = block["text"] as? String, isTyped(text) { return text }
        }
        return nil
    }

    /// Skips the command and caveat wrappers Claude Code records as user lines.
    private static func isTyped(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.hasPrefix("<")
    }
}
