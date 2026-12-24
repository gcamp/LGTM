import Foundation

/// Where LGTM keeps its state: ~/Library/Application Support/LGTM, or $LGTM_HOME for debug runs on a copy.
public enum LGTMPaths {
    public static let root = ProcessInfo.processInfo.environment["LGTM_HOME"].map { URL(fileURLWithPath: $0) }
        ?? (isTesting ? testRoot : URL.applicationSupportDirectory.appendingPathComponent("LGTM"))
    /// Tests must not open the real database: a new migration would lock the installed app and CLI out of it.
    private static let isTesting = ["swiftpm-testing-helper", "xctest"].contains(ProcessInfo.processInfo.processName)
    private static let testRoot = URL.temporaryDirectory.appendingPathComponent("LGTMTests-\(ProcessInfo.processInfo.processIdentifier)")
    public static let database = root.appendingPathComponent("LGTM.sqlite")
    public static let projects = projects(in: root)

    /// The project's shared notes, read and updated by every session that works on it.
    public static func projectNotes(_ id: ProjectID) -> URL {
        projectNotes(id, in: root)
    }

    static func projects(in root: URL) -> URL {
        root.appendingPathComponent("Projects")
    }

    static func projectNotes(_ id: ProjectID, in root: URL) -> URL {
        projects(in: root).appendingPathComponent(id).appendingPathComponent("NOTES.md")
    }
}

/// JSON coding for the database's JSON columns and the CLI's output: ISO-8601 dates, with or without fractional seconds.
public enum StateCoding {
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(decodeDate)
        return decoder
    }

    public static func encoder(pretty: Bool = true) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// Compact JSON for a column.
    public static func json<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try encoder(pretty: false).encode(value), as: UTF8.self)
    }

    public static func decode<T: Decodable>(_ type: T.Type, json: String?) -> T? {
        guard let json else { return nil }
        return try? decoder().decode(type, from: Data(json.utf8))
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
