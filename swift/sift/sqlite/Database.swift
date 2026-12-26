import Foundation
import SQLite3

public struct SQLiteError: Error, CustomStringConvertible, LocalizedError {
    public let code: Int32
    public let message: String
    public let sql: String?

    public var description: String {
        guard let sql else { return "sqlite: \(message) (\(code))" }
        return "sqlite: \(message) (\(code)): \(sql)"
    }

    /// The statement isn't included because this is shown to the user.
    public var errorDescription: String? { "sqlite: \(message) (\(code))" }
}

/// A value which can be bound to a parameter or read from a column.
public enum Value: Equatable, Hashable, Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

public protocol ValueConvertible {
    var sqliteValue: Value { get }
}

extension Value: ValueConvertible {
    public var sqliteValue: Value { self }
}

extension Int: ValueConvertible {
    public var sqliteValue: Value { .integer(Int64(self)) }
}

extension Int64: ValueConvertible {
    public var sqliteValue: Value { .integer(self) }
}

extension Bool: ValueConvertible {
    public var sqliteValue: Value { .integer(self ? 1 : 0) }
}

extension Double: ValueConvertible {
    public var sqliteValue: Value { .real(self) }
}

extension String: ValueConvertible {
    public var sqliteValue: Value { .text(self) }
}

extension Data: ValueConvertible {
    public var sqliteValue: Value { .blob(self) }
}

extension Optional: ValueConvertible where Wrapped: ValueConvertible {
    public var sqliteValue: Value { self?.sqliteValue ?? .null }
}

/// The current row of a query. It is only valid inside the closure which receives it.
public struct Row {
    fileprivate let statement: OpaquePointer

    public func isNull(_ column: Int) -> Bool {
        sqlite3_column_type(statement, Int32(column)) == SQLITE_NULL
    }

    public func int64(_ column: Int) -> Int64 {
        sqlite3_column_int64(statement, Int32(column))
    }

    public func int(_ column: Int) -> Int {
        Int(int64(column))
    }

    public func bool(_ column: Int) -> Bool {
        int64(column) != 0
    }

    public func double(_ column: Int) -> Double {
        sqlite3_column_double(statement, Int32(column))
    }

    public func string(_ column: Int) -> String {
        guard let text = sqlite3_column_text(statement, Int32(column)) else { return "" }
        return String(cString: text)
    }

    public func data(_ column: Int) -> Data {
        guard let bytes = sqlite3_column_blob(statement, Int32(column)) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, Int32(column))))
    }

    public func optionalInt64(_ column: Int) -> Int64? { isNull(column) ? nil : int64(column) }
    public func optionalInt(_ column: Int) -> Int? { isNull(column) ? nil : int(column) }
    public func optionalDouble(_ column: Int) -> Double? { isNull(column) ? nil : double(column) }
    public func optionalString(_ column: Int) -> String? { isNull(column) ? nil : string(column) }
    public func optionalData(_ column: Int) -> Data? { isNull(column) ? nil : data(column) }
}

/// A connection to a SQLite database. All operations are serialized by a lock, so that an instance can be shared between threads.
/// Open another instance of the same file to read concurrently with a writer.
public final class Database: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private let handle: OpaquePointer
    private var statements: [String: OpaquePointer] = [:]
    private var transactionDepth = 0

    /// Opens the database at the path with WAL. ":memory:" opens a private in-memory database.
    public init(path: String, readOnly: Bool = false) throws {
        var db: OpaquePointer?
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_NOMUTEX
        let code = sqlite3_open_v2(path, &db, flags, nil)
        guard code == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
            sqlite3_close_v2(db)
            throw SQLiteError(code: code, message: message, sql: nil)
        }
        handle = db
        sqlite3_busy_timeout(db, 10_000)
        if !readOnly {
            try execute("PRAGMA journal_mode = WAL")
            try execute("PRAGMA synchronous = NORMAL")
            try execute("PRAGMA foreign_keys = ON")
        }
        try execute("PRAGMA mmap_size = 1073741824")
        try execute("PRAGMA cache_size = -65536")
    }

    deinit {
        for statement in statements.values {
            sqlite3_finalize(statement)
        }
        sqlite3_close_v2(handle)
    }

    public var lastInsertRowID: Int64 {
        lock.withLock { sqlite3_last_insert_rowid(handle) }
    }

    public var userVersion: Int {
        get throws { try queryOne("PRAGMA user_version") { $0.int(0) } ?? 0 }
    }

    /// Runs one or more statements which take no parameters.
    public func executeScript(_ sql: String) throws {
        try lock.withLock {
            let code = sqlite3_exec(handle, sql, nil, nil, nil)
            guard code == SQLITE_OK else { throw error(code, sql: sql) }
        }
    }

    public func execute(_ sql: String, _ parameters: [any ValueConvertible] = []) throws {
        try forEach(sql, parameters) { _ in }
    }

    public func query<T>(_ sql: String, _ parameters: [any ValueConvertible] = [], _ transform: (Row) throws -> T) throws -> [T] {
        var result: [T] = []
        try forEach(sql, parameters) { result.append(try transform($0)) }
        return result
    }

    public func queryOne<T>(_ sql: String, _ parameters: [any ValueConvertible] = [], _ transform: (Row) throws -> T) throws -> T? {
        var result: T?
        try forEach(sql, parameters) { row in
            if result == nil {
                result = try transform(row)
            }
        }
        return result
    }

    public func forEach(_ sql: String, _ parameters: [any ValueConvertible] = [], _ body: (Row) throws -> Void) throws {
        try lock.withLock {
            let statement = try take(sql)
            defer { give(statement, sql: sql) }
            for (index, parameter) in parameters.enumerated() {
                try bind(parameter.sqliteValue, to: statement, at: Int32(index + 1), sql: sql)
            }
            while true {
                let code = sqlite3_step(statement)
                switch code {
                case SQLITE_ROW:
                    try body(Row(statement: statement))
                case SQLITE_DONE:
                    return
                default:
                    throw error(code, sql: sql)
                }
            }
        }
    }

    /// Runs the body in a transaction. It is rolled back when the body throws. A nested call joins the outer transaction.
    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            if transactionDepth > 0 {
                return try body()
            }
            try execute("BEGIN IMMEDIATE")
            transactionDepth += 1
            defer { transactionDepth -= 1 }
            do {
                let result = try body()
                try execute("COMMIT")
                return result
            } catch {
                if sqlite3_get_autocommit(handle) == 0 {
                    try? execute("ROLLBACK")
                }
                throw error
            }
        }
    }

    private func take(_ sql: String) throws -> OpaquePointer {
        if let statement = statements.removeValue(forKey: sql) {
            return statement
        }
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw error(code, sql: sql) }
        return statement
    }

    private func give(_ statement: OpaquePointer, sql: String) {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        if statements[sql] != nil || statements.count >= 128 {
            sqlite3_finalize(statement)
            return
        }
        statements[sql] = statement
    }

    private func bind(_ value: Value, to statement: OpaquePointer, at index: Int32, sql: String) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let code: Int32
        switch value {
        case .null:
            code = sqlite3_bind_null(statement, index)
        case .integer(let v):
            code = sqlite3_bind_int64(statement, index, v)
        case .real(let v):
            code = sqlite3_bind_double(statement, index, v)
        case .text(let v):
            code = sqlite3_bind_text(statement, index, v, -1, transient)
        case .blob(let v):
            code = v.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return sqlite3_bind_zeroblob(statement, index, 0) }
                return sqlite3_bind_blob64(statement, index, base, sqlite3_uint64(buffer.count), transient)
            }
        }
        guard code == SQLITE_OK else { throw error(code, sql: sql) }
    }

    private func error(_ code: Int32, sql: String) -> SQLiteError {
        SQLiteError(code: code, message: String(cString: sqlite3_errmsg(handle)), sql: sql)
    }
}
