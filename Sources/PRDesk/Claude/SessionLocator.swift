import Foundation

/// A Claude Code session found from its transcript in ~/.claude/projects.
struct ClaudeSessionLocation: Hashable, Sendable {
    var sessionId: String
    var cwd: String?
    var transcript: URL
    var modified: Date
}

enum SessionLocator {
    static let projectsDirectory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")

    /// The most recently modified transcript with a line whose "gitBranch" is `branch`.
    static func mostRecentSession(onBranch branch: String) -> ClaudeSessionLocation? {
        guard let needle = "\"gitBranch\":\(jsonString(branch))".data(using: .utf8) else { return nil }
        for (transcript, modified) in transcriptsNewestFirst() {
            guard let data = try? Data(contentsOf: transcript, options: .alwaysMapped),
                  let match = data.range(of: needle)
            else { continue }
            let fields = lineFields(around: match, in: data)
            let sessionId = fields?["sessionId"] as? String ?? transcript.deletingPathExtension().lastPathComponent
            return ClaudeSessionLocation(sessionId: sessionId, cwd: fields?["cwd"] as? String, transcript: transcript, modified: modified)
        }
        return nil
    }

    private static func transcriptsNewestFirst() -> [(URL, Date)] {
        let manager = FileManager.default
        let projects = (try? manager.contentsOfDirectory(at: projectsDirectory, includingPropertiesForKeys: nil)) ?? []
        var transcripts: [(URL, Date)] = []
        for project in projects {
            let files = (try? manager.contentsOfDirectory(at: project, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files where file.pathExtension == "jsonl" {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                transcripts.append((file, modified))
            }
        }
        return transcripts.sorted { $0.1 > $1.1 }
    }

    /// Parses the JSONL line containing `range`.
    private static func lineFields(around range: Range<Data.Index>, in data: Data) -> [String: Any]? {
        let newline = UInt8(ascii: "\n")
        let start = data[..<range.lowerBound].lastIndex(of: newline).map { $0 + 1 } ?? data.startIndex
        let end = data[range.upperBound...].firstIndex(of: newline) ?? data.endIndex
        return (try? JSONSerialization.jsonObject(with: data[start..<end])) as? [String: Any]
    }

    private static func jsonString(_ string: String) -> String {
        let data = (try? JSONEncoder().encode(string)) ?? Data()
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
    }
}
