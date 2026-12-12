import Foundation

/// Locations of LGTM's on-disk state under ~/.lgtm, or under $PRDESK_HOME for debug runs on a copy.
enum PRDeskPaths {
    static let root = ProcessInfo.processInfo.environment["PRDESK_HOME"].map { URL(fileURLWithPath: $0) }
        ?? DataFolderMigration.migratedDefaultRoot()
    static let trials = root.appendingPathComponent("trials")
    static let reviews = root.appendingPathComponent("reviews")
    static let pullRequests = root.appendingPathComponent("prs")
    static let repoPaths = root.appendingPathComponent("repo-paths.json")
    static let handledReviews = root.appendingPathComponent("handled.json")
    static let snoozed = root.appendingPathComponent("snoozed.json")
    static let replies = root.appendingPathComponent("replies")
    static let projects = root.appendingPathComponent("projects")
    /// Inbox threads marked done here: GitHub's API keeps listing them, so LGTM has to remember.
    static let inboxDone = root.appendingPathComponent("inbox-done.json")
    /// Sessions whose "Suggested project" the user dismissed.
    static let dismissedSuggestions = root.appendingPathComponent("dismissed-project-suggestions.json")

    static func projectRecord(_ id: ProjectID) -> URL {
        projects.appendingPathComponent(id).appendingPathComponent("project.json")
    }

    /// The project's shared notes, read and updated by every session that works on it.
    static func projectNotes(_ id: ProjectID) -> URL {
        projects.appendingPathComponent(id).appendingPathComponent("NOTES.md")
    }

    static func trialRecord(_ id: TrialID) -> URL {
        trials.appendingPathComponent("\(id).json")
    }

    /// Where Claude appends its replies to a review's comments, one JSON object per line.
    static func replies(for storageKey: String) -> URL {
        replies.appendingPathComponent("\(storageKey).jsonl")
    }

    /// "owner/name" + number → "owner_name_<n>", the key for per-PR files.
    static func pullRequestKey(repo: String, number: Int) -> String {
        "\(repo.replacingOccurrences(of: "/", with: "_"))_\(number)"
    }
}

/// Moves the data folder from its PRDesk-era name, ~/.lgtm, to ~/.lgtm.
enum DataFolderMigration {
    enum Outcome: Equatable {
        case nothingToMigrate, alreadyMigrated, moved, bothExist, failed
    }

    static func migratedDefaultRoot() -> URL {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let legacy = home.appendingPathComponent(".prdesk")
        let root = home.appendingPathComponent(".lgtm")
        // If the move failed, keep reading the old folder rather than starting empty.
        return migrate(from: legacy, to: root) == .failed ? legacy : root
    }

    /// Leaves a symlink at the old path: sessions that loaded the old skill or prompts still write there.
    static func migrate(from legacy: URL, to root: URL, fileManager: FileManager = .default) -> Outcome {
        let legacyIsLink = (try? fileManager.destinationOfSymbolicLink(atPath: legacy.path)) != nil
        if legacyIsLink { return .alreadyMigrated }
        guard fileManager.fileExists(atPath: legacy.path) else { return .nothingToMigrate }
        // Never merge two real folders automatically; the app keeps using the new one.
        guard !fileManager.fileExists(atPath: root.path) else { return .bothExist }
        do {
            try fileManager.moveItem(at: legacy, to: root)
            try fileManager.createSymbolicLink(at: legacy, withDestinationURL: root)
            return .moved
        } catch {
            NSLog("LGTM: could not move \(legacy.path) to \(root.path): \(error)")
            return fileManager.fileExists(atPath: root.path) ? .moved : .failed
        }
    }
}

/// JSON coding shared by every ~/.lgtm file: ISO-8601 dates, with or without fractional seconds.
enum StateCoding {
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(decodeDate)
        return decoder
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder().decode(type, from: data)
    }

    static func save<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder().encode(value).write(to: url, options: .atomic)
    }

    private static func decodeDate(_ decoder: Decoder) throws -> Date {
        let string = try decoder.singleValueContainer().decode(String.self)
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = plain.date(from: string) ?? fractional.date(from: string) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not ISO-8601: \(string)"))
        }
        return date
    }
}
