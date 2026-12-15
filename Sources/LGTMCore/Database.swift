import Foundation
import SQLite3

/// A value bound to a statement or read from a row.
public enum SQLValue: Hashable, Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
}

public protocol SQLValueConvertible {
    var sqlValue: SQLValue { get }
}

extension SQLValue: SQLValueConvertible {
    public var sqlValue: SQLValue { self }
}

extension String: SQLValueConvertible {
    public var sqlValue: SQLValue { .text(self) }
}

extension Int: SQLValueConvertible {
    public var sqlValue: SQLValue { .integer(Int64(self)) }
}

extension Int64: SQLValueConvertible {
    public var sqlValue: SQLValue { .integer(self) }
}

extension Double: SQLValueConvertible {
    public var sqlValue: SQLValue { .real(self) }
}

extension Bool: SQLValueConvertible {
    public var sqlValue: SQLValue { .integer(self ? 1 : 0) }
}

/// Dates are stored as Unix seconds, so `datetime(column, 'unixepoch')` reads them in the sqlite3 shell.
extension Date: SQLValueConvertible {
    public var sqlValue: SQLValue { .real(timeIntervalSince1970) }
}

extension Optional: SQLValueConvertible where Wrapped: SQLValueConvertible {
    public var sqlValue: SQLValue { map(\.sqlValue) ?? .null }
}

/// One result row, by column name.
public struct Row: Sendable {
    let values: [String: SQLValue]

    public subscript(column: String) -> SQLValue { values[column] ?? .null }

    public func string(_ column: String) -> String? {
        switch self[column] {
        case .text(let text): text
        case .integer(let value): String(value)
        case .real(let value): String(value)
        case .null: nil
        }
    }

    public func int(_ column: String) -> Int? {
        switch self[column] {
        case .integer(let value): Int(value)
        case .real(let value): Int(value)
        case .text(let text): Int(text)
        case .null: nil
        }
    }

    public func int64(_ column: String) -> Int64? {
        int(column).map(Int64.init)
    }

    public func double(_ column: String) -> Double? {
        switch self[column] {
        case .integer(let value): Double(value)
        case .real(let value): value
        case .text(let text): Double(text)
        case .null: nil
        }
    }

    public func bool(_ column: String) -> Bool? {
        int(column).map { $0 != 0 }
    }

    public func date(_ column: String) -> Date? {
        double(column).map(Date.init(timeIntervalSince1970:))
    }

    /// A JSON column; nil when NULL or when it doesn't decode.
    public func json<T: Decodable>(_ type: T.Type, _ column: String) -> T? {
        StateCoding.decode(type, json: string(column))
    }
}

public struct DatabaseError: Error, CustomStringConvertible, Equatable {
    public var code: Int32
    public var message: String

    public var description: String { message }
}

/// A SQLite connection. Every call holds one lock, so the connection can be shared across threads; other processes
/// (the app and the `lgtm` CLI) share the file through WAL and wait for each other's writes with a busy timeout.
public final class Database: @unchecked Sendable {
    /// Posted after writes to trials, projects or replies, so the app reloads what the CLI changed.
    public static let changeNotification = "me.gcamp.lgtm.changed"

    /// The app's database; in memory if the file can't be opened, so the app still runs.
    public static let shared: Database = {
        do {
            return try open()
        } catch {
            NSLog("LGTM: \(error); keeping state in memory for this run")
            return try! Database(path: ":memory:")
        }
    }()

    public let path: String
    /// The folder holding the database, where project notes live too.
    public let folder: URL
    private let handle: OpaquePointer
    private let lock = NSRecursiveLock()
    private var transactionDepth = 0
    private let changeNotification: String?

    /// The database at `LGTMPaths.database`, created with its folder when missing.
    public static func open(at url: URL = LGTMPaths.database) throws -> Database {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try Database(path: url.path, changeNotification: changeNotification)
    }

    /// `readOnly` opens another app's database as it is: no pragmas, no migration, no writes.
    public init(
        path: String, changeNotification: String? = nil, busyTimeout: Duration = .seconds(5), readOnly: Bool = false
    ) throws {
        var opened: OpaquePointer?
        let mode = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let status = sqlite3_open_v2(path, &opened, mode | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let opened else {
            let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
            sqlite3_close_v2(opened)
            throw DatabaseError(code: status, message: "Can't open \(path): \(message)")
        }
        self.path = path
        folder = path == ":memory:" ? LGTMPaths.root : URL(fileURLWithPath: path).deletingLastPathComponent()
        handle = opened
        self.changeNotification = changeNotification
        sqlite3_busy_timeout(handle, Int32(busyTimeout.components.seconds * 1000))
        guard !readOnly else { return }
        try executeScript("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON;")
        try Schema.migrate(self)
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    // MARK: - Statements

    public func execute(_ sql: String, _ values: any SQLValueConvertible...) throws {
        _ = try run(sql, values, collectRows: false)
    }

    public func execute(_ sql: String, values: [any SQLValueConvertible]) throws {
        _ = try run(sql, values, collectRows: false)
    }

    public func query(_ sql: String, _ values: any SQLValueConvertible...) throws -> [Row] {
        try run(sql, values, collectRows: true)
    }

    public func query(_ sql: String, values: [any SQLValueConvertible]) throws -> [Row] {
        try run(sql, values, collectRows: true)
    }

    /// Several statements without parameters, e.g. a migration.
    public func executeScript(_ sql: String) throws {
        try lock.withLock {
            var message: UnsafeMutablePointer<CChar>?
            let status = sqlite3_exec(handle, sql, nil, nil, &message)
            defer { sqlite3_free(message) }
            guard status == SQLITE_OK else {
                throw DatabaseError(code: status, message: message.map { String(cString: $0) } ?? "SQLite error \(status)")
            }
        }
    }

    /// Runs `body` in one write transaction, rolled back if it throws. Nested calls join the outer transaction.
    @discardableResult
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard transactionDepth == 0 else {
            transactionDepth += 1
            defer { transactionDepth -= 1 }
            return try body()
        }
        // IMMEDIATE takes the write lock up front, so two writers wait on the busy timeout instead of deadlocking.
        try executeScript("BEGIN IMMEDIATE")
        transactionDepth = 1
        defer { transactionDepth = 0 }
        do {
            let result = try body()
            try executeScript("COMMIT")
            return result
        } catch {
            try? executeScript("ROLLBACK")
            throw error
        }
    }

    /// Tells the app that trials, projects or replies changed. Call it after the transaction commits.
    public func notifyChanged() {
        guard let changeNotification else { return }
        ChangeNotice.post(changeNotification)
    }

    var userVersion: Int {
        get throws { try query("PRAGMA user_version").first?.int("user_version") ?? 0 }
    }

    private func run(_ sql: String, _ values: [any SQLValueConvertible], collectRows: Bool) throws -> [Row] {
        try lock.withLock {
            var statement: OpaquePointer?
            try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil), sql)
            defer { sqlite3_finalize(statement) }
            for (index, value) in values.enumerated() {
                try check(bind(value.sqlValue, at: Int32(index + 1), in: statement), sql)
            }
            var rows: [Row] = []
            while true {
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { break }
                try check(status == SQLITE_ROW ? SQLITE_OK : status, sql)
                if collectRows { rows.append(row(of: statement)) }
            }
            return rows
        }
    }

    private func bind(_ value: SQLValue, at index: Int32, in statement: OpaquePointer?) -> Int32 {
        switch value {
        case .null: sqlite3_bind_null(statement, index)
        case .integer(let integer): sqlite3_bind_int64(statement, index, integer)
        case .real(let real): sqlite3_bind_double(statement, index, real)
        case .text(let text): sqlite3_bind_text(statement, index, text, -1, Self.transient)
        }
    }

    private func row(of statement: OpaquePointer?) -> Row {
        var values: [String: SQLValue] = [:]
        for column in 0..<sqlite3_column_count(statement) {
            let name = String(cString: sqlite3_column_name(statement, column))
            switch sqlite3_column_type(statement, column) {
            case SQLITE_INTEGER: values[name] = .integer(sqlite3_column_int64(statement, column))
            case SQLITE_FLOAT: values[name] = .real(sqlite3_column_double(statement, column))
            case SQLITE_NULL: values[name] = .null
            default:
                let count = Int(sqlite3_column_bytes(statement, column))
                let bytes = sqlite3_column_text(statement, column)
                values[name] = .text(bytes.map { String(decoding: UnsafeBufferPointer(start: $0, count: count), as: UTF8.self) } ?? "")
            }
        }
        return Row(values: values)
    }

    private func check(_ status: Int32, _ sql: String) throws {
        guard status != SQLITE_OK else { return }
        let message = String(cString: sqlite3_errmsg(handle))
        throw DatabaseError(code: status, message: "\(message) (in \(sql.split(separator: "\n").first ?? ""))")
    }

    /// SQLITE_TRANSIENT, which Swift doesn't import: SQLite copies the bound text before the call returns.
    private static var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }
}
