import Foundation
import SQLite3

nonisolated(unsafe) private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum SQLiteValue: Sendable, Hashable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    public init(_ string: String?) { self = string.map { .text($0) } ?? .null }
    public init(_ int: Int?) { self = int.map { .integer(Int64($0)) } ?? .null }
    public init(_ double: Double?) { self = double.map { .real($0) } ?? .null }
    public init(_ date: Date?) { self = date.map { .real($0.timeIntervalSince1970) } ?? .null }
    public init(_ bool: Bool) { self = .integer(bool ? 1 : 0) }
}

public struct SQLiteRow: Sendable {
    public let values: [String: SQLiteValue]

    public func string(_ column: String) -> String? {
        if case .text(let s) = values[column] { return s }
        return nil
    }

    public func int(_ column: String) -> Int? {
        switch values[column] {
        case .integer(let v): Int(v)
        case .real(let v): Int(v)
        default: nil
        }
    }

    public func double(_ column: String) -> Double? {
        switch values[column] {
        case .integer(let v): Double(v)
        case .real(let v): v
        default: nil
        }
    }

    public func date(_ column: String) -> Date? {
        double(column).map(Date.init(timeIntervalSince1970:))
    }

    public func data(_ column: String) -> Data? {
        if case .blob(let d) = values[column] { return d }
        return nil
    }
}

public struct DatabaseError: Error, LocalizedError, Sendable, Equatable {
    public let code: Int32
    public let message: String
    public var errorDescription: String? { "SQLite error \(code): \(message)" }
}

public struct Migration: Sendable {
    public let version: Int
    public let name: String
    public let statements: [String]

    public init(version: Int, name: String, statements: [String]) {
        self.version = version
        self.name = name
        self.statements = statements
    }
}

/// Thread-safe SQLite connection. All access is serialised by the actor.
public actor Database {
    nonisolated(unsafe) private let handle: OpaquePointer
    public nonisolated let url: URL?

    /// - Parameter url: file location, or `nil` for an in-memory database.
    public init(url: URL?) throws {
        var db: OpaquePointer?
        let path = url?.path ?? ":memory:"
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unable to open database"
            sqlite3_close(db)
            throw DatabaseError(code: rc, message: message)
        }
        sqlite3_busy_timeout(db, 5_000)
        try Self.exec(db, "PRAGMA foreign_keys = ON")
        if url != nil { try Self.exec(db, "PRAGMA journal_mode = WAL") }
        self.handle = db
        self.url = url
    }

    deinit { sqlite3_close_v2(handle) }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &err)
        if rc != SQLITE_OK {
            let message = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw DatabaseError(code: rc, message: message)
        }
    }

    /// Executes one or more statements without parameters.
    public func executeScript(_ sql: String) throws {
        try Self.exec(handle, sql)
    }

    @discardableResult
    public func execute(_ sql: String, _ params: [SQLiteValue] = []) throws -> Int {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, params)
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW { rc = sqlite3_step(stmt) }
        guard rc == SQLITE_DONE else { throw currentError(rc) }
        return Int(sqlite3_changes(handle))
    }

    public func query(_ sql: String, _ params: [SQLiteValue] = []) throws -> [SQLiteRow] {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt, params)
        var rows: [SQLiteRow] = []
        let columnCount = sqlite3_column_count(stmt)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw currentError(rc) }
            var values: [String: SQLiteValue] = [:]
            for i in 0..<columnCount {
                let name = String(cString: sqlite3_column_name(stmt, i))
                values[name] = columnValue(stmt, i)
            }
            rows.append(SQLiteRow(values: values))
        }
        return rows
    }

    public var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(handle) }

    public func transaction<T: Sendable>(_ body: @Sendable (isolated Database) throws -> T) throws -> T {
        try executeScript("BEGIN IMMEDIATE")
        do {
            let result = try body(self)
            try executeScript("COMMIT")
            return result
        } catch {
            try? executeScript("ROLLBACK")
            throw error
        }
    }

    public func userVersion() throws -> Int {
        try query("PRAGMA user_version").first?.int("user_version") ?? 0
    }

    /// Applies pending migrations in order, each inside its own transaction.
    @discardableResult
    public func migrate(_ migrations: [Migration]) throws -> Int {
        let current = try userVersion()
        for migration in migrations.sorted(by: { $0.version < $1.version }) where migration.version > current {
            try transaction { db in
                for statement in migration.statements { try db.executeScript(statement) }
                try db.executeScript("PRAGMA user_version = \(migration.version)")
            }
        }
        return try userVersion()
    }

    /// Writes a consistent copy of the database to `destination` (must not exist).
    public func backup(to destination: URL) throws {
        try execute("VACUUM INTO ?", [.text(destination.path)])
    }

    public func integrityCheck() throws -> Bool {
        try query("PRAGMA integrity_check").first?.string("integrity_check") == "ok"
    }

    // MARK: - Private

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else { throw currentError(rc) }
        return stmt
    }

    private func bind(_ stmt: OpaquePointer, _ params: [SQLiteValue]) throws {
        for (offset, value) in params.enumerated() {
            let index = Int32(offset + 1)
            let rc: Int32
            switch value {
            case .null: rc = sqlite3_bind_null(stmt, index)
            case .integer(let v): rc = sqlite3_bind_int64(stmt, index, v)
            case .real(let v): rc = sqlite3_bind_double(stmt, index, v)
            case .text(let v): rc = sqlite3_bind_text(stmt, index, v, -1, SQLITE_TRANSIENT)
            case .blob(let data):
                if data.isEmpty {
                    rc = sqlite3_bind_zeroblob(stmt, index, 0)
                } else {
                    rc = data.withUnsafeBytes {
                        sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT)
                    }
                }
            }
            guard rc == SQLITE_OK else { throw currentError(rc) }
        }
    }

    private func columnValue(_ stmt: OpaquePointer, _ i: Int32) -> SQLiteValue {
        switch sqlite3_column_type(stmt, i) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(stmt, i))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(stmt, i))
        case SQLITE_TEXT: return .text(String(cString: sqlite3_column_text(stmt, i)))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(stmt, i))
            guard let ptr = sqlite3_column_blob(stmt, i), count > 0 else { return .blob(Data()) }
            return .blob(Data(bytes: ptr, count: count))
        default: return .null
        }
    }

    private func currentError(_ rc: Int32) -> DatabaseError {
        DatabaseError(code: rc, message: String(cString: sqlite3_errmsg(handle)))
    }
}
