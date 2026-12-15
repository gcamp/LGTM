import Foundation
import LGTMCore

/// Which Claude session each T3 thread runs, from T3's own database opened read-only.
enum T3SessionMap {
    private static let sessionColumn = "json_extract(p.payload_json, '$.nativeThreadRef.nativeId')"
    static let threadsQuery = """
        SELECT t.thread_id AS thread_id, \(sessionColumn) AS session_id
        FROM orchestration_v2_projection_threads t
        JOIN orchestration_v2_projection_provider_threads p ON p.provider_thread_id = t.active_provider_thread_id
        WHERE t.deleted_at IS NULL AND json_valid(p.payload_json)
        """

    static func sessionId(ofThread threadId: String, in database: URL = T3Home.stateDatabase) throws -> String? {
        try rows("\(threadsQuery) AND t.thread_id = ?", [threadId], in: database).first?.string("session_id")
    }

    /// The thread running `sessionId`, nil for a plain Claude Code session; throws when T3's database can't be read.
    static func threadId(ofSession sessionId: String, in database: URL = T3Home.stateDatabase) throws -> String? {
        try rows("\(threadsQuery) AND \(sessionColumn) = ?", [sessionId], in: database).first?.string("thread_id")
    }

    /// Which of `sessionIds` T3 runs, in one read, for lists of sessions.
    @concurrent static func t3Sessions(among sessionIds: [String], in database: URL = T3Home.stateDatabase) async -> Set<String> {
        let all = (try? rows(threadsQuery, [], in: database)) ?? []
        return Set(all.compactMap { $0.string("session_id") }).intersection(sessionIds)
    }

    /// No T3 database means no T3 threads; one that can't be read is an error, not an empty answer.
    private static func rows(_ sql: String, _ values: [String], in database: URL) throws -> [Row] {
        guard FileManager.default.fileExists(atPath: database.path) else { return [] }
        let db = try Database(path: database.path, busyTimeout: .seconds(1), readOnly: true)
        return try db.query(sql, values: values)
    }
}
