import Foundation
#if os(Linux) || os(Windows) || os(Android)
// Bundled SQLite, since these platforms don't provide a system SQLite3 module
import SwiftToolchainCSQLite
#else
import SQLite3
#endif

/**
 An error produced by the SQLite storage.
 */
public enum SQLiteStorageError: Error, CustomStringConvertible {

    /// An SQLite function returned an error code
    case sqlite(code: Int32, message: String)

    /// A stored value could not be decoded
    case invalidValue(String)

    /// The database was created by a newer version of the library
    case unsupportedSchemaVersion(Int)

    /// A textual description of the error
    public var description: String {
        switch self {
        case .sqlite(let code, let message): "SQLite error \(code): \(message)"
        case .invalidValue(let message): "Invalid stored value: \(message)"
        case .unsupportedSchemaVersion(let version): "Unsupported database schema version \(version)"
        }
    }
}

/// Instructs SQLite to copy bound text and blobs immediately
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/**
 A thin wrapper around an SQLite database connection.

 The connection is not thread-safe, access must be synchronized by the owner.
 */
final class SQLiteConnection {

    /// The underlying SQLite connection handle
    let handle: OpaquePointer

    /**
     Open or create a database.
     - Parameter path: The path of the database file, or `:memory:` for an in-memory database
     - Throws: ``SQLiteStorageError/sqlite(code:message:)``, if the database can't be opened
     */
    init(path: String) throws {
        var handle: OpaquePointer?
        // Access is synchronized by the storage, so SQLite doesn't need to lock
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        let code = sqlite3_open_v2(path, &handle, flags, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Failed to open database"
            sqlite3_close_v2(handle)
            throw SQLiteStorageError.sqlite(code: code, message: message)
        }
        self.handle = handle
    }

    deinit {
        // `close_v2` defers closing until all statements are finalized
        sqlite3_close_v2(handle)
    }

    /// The message of the most recent error on the connection
    var errorMessage: String {
        String(cString: sqlite3_errmsg(handle))
    }

    /**
     Check the result code of an SQLite function.
     - Parameter code: The code returned by an SQLite function
     - Throws: ``SQLiteStorageError/sqlite(code:message:)``, if the code is not `SQLITE_OK`
     */
    func check(_ code: Int32) throws {
        guard code == SQLITE_OK else {
            throw SQLiteStorageError.sqlite(code: code, message: errorMessage)
        }
    }

    /**
     Execute one or more SQL statements without parameters.
     - Parameter sql: The SQL statements, separated by semicolons
     - Throws: ``SQLiteStorageError/sqlite(code:message:)``, if a statement fails
     */
    func execute(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    /**
     Prepare a statement that is reused many times.
     - Parameter sql: The SQL of a single statement, with parameters in the form `?NNN`
     - Returns: The prepared statement
     - Throws: ``SQLiteStorageError/sqlite(code:message:)``, if the statement is invalid
     */
    func prepare(_ sql: String) throws -> SQLiteStatement {
        try SQLiteStatement(connection: self, sql: sql)
    }

    /// The number of rows modified by the most recent statement
    var changes: Int {
        Int(sqlite3_changes64(handle))
    }

    /// The rowid of the most recent successful insert
    var lastInsertRowId: Int64 {
        sqlite3_last_insert_rowid(handle)
    }
}

/**
 A prepared SQLite statement.

 Statements are reset automatically when ``use(_:)`` completes, so they can be reused immediately.
 */
final class SQLiteStatement {

    /// The connection of the statement, kept alive as long as the statement exists
    private let connection: SQLiteConnection

    /// The underlying SQLite statement handle
    private let handle: OpaquePointer

    /**
     Compile a statement.
     - Parameter connection: The connection to prepare the statement on
     - Parameter sql: The SQL of a single statement, with parameters in the form `?NNN`
     - Throws: ``SQLiteStorageError/sqlite(code:message:)``, if the statement is invalid
     */
    init(connection: SQLiteConnection, sql: String) throws {
        var handle: OpaquePointer?
        // Statements are kept for the lifetime of the storage
        let code = sqlite3_prepare_v3(connection.handle, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &handle, nil)
        guard code == SQLITE_OK, let handle else {
            throw SQLiteStorageError.sqlite(code: code, message: connection.errorMessage)
        }
        self.connection = connection
        self.handle = handle
    }

    deinit {
        sqlite3_finalize(handle)
    }

    /**
     Run a closure with the statement, and reset it afterwards.

     The bindings are cleared after the closure completes, so that no values leak into the next use.
     - Parameter body: The closure to bind parameters, execute the statement, and read the results
     - Returns: The result of `body`
     */
    @discardableResult
    func use<T>(_ body: (SQLiteStatement) throws -> T) rethrows -> T {
        defer {
            sqlite3_reset(handle)
            sqlite3_clear_bindings(handle)
        }
        return try body(self)
    }

    /// Reset the statement for another execution in ``use(_:)``, keeping the bindings
    func reset() {
        sqlite3_reset(handle)
    }

    // MARK: Binding

    // Parameter indices start at 1, matching the `?NNN` placeholders in the SQL

    /**
     Bind an integer to a parameter.
     - Parameter value: The value to bind
     - Parameter index: The index of the parameter, starting at 1
     */
    func bind(_ value: Int64, at index: Int32) throws {
        try connection.check(sqlite3_bind_int64(handle, index, value))
    }

    /**
     Bind an integer to a parameter.
     - Parameter value: The value to bind
     - Parameter index: The index of the parameter, starting at 1
     */
    func bind(_ value: Int, at index: Int32) throws {
        try bind(Int64(value), at: index)
    }

    /**
     Bind a floating point value to a parameter.
     - Parameter value: The value to bind. `NaN` is stored as `NULL` by SQLite.
     - Parameter index: The index of the parameter, starting at 1
     */
    func bind(_ value: Double, at index: Int32) throws {
        try connection.check(sqlite3_bind_double(handle, index, value))
    }

    /**
     Bind a string to a parameter as UTF-8 `TEXT`.
     - Parameter value: The value to bind. The string is copied by SQLite.
     - Parameter index: The index of the parameter, starting at 1
     */
    func bind(_ value: String, at index: Int32) throws {
        var value = value
        let code = value.withUTF8 { buffer in
            // A `nil` pointer would bind NULL instead of an empty string
            guard let base = buffer.baseAddress else {
                return sqlite3_bind_text(handle, index, "", 0, SQLITE_TRANSIENT)
            }
            return base.withMemoryRebound(to: CChar.self, capacity: buffer.count) {
                sqlite3_bind_text(handle, index, $0, Int32(buffer.count), SQLITE_TRANSIENT)
            }
        }
        try connection.check(code)
    }

    /**
     Bind data to a parameter as `BLOB`.
     - Parameter value: The value to bind. The data is copied by SQLite.
     - Parameter index: The index of the parameter, starting at 1
     */
    func bind(_ value: Data, at index: Int32) throws {
        let code = value.withUnsafeBytes { buffer in
            // A `nil` pointer would bind NULL instead of an empty blob
            guard let base = buffer.baseAddress, buffer.count > 0 else {
                return sqlite3_bind_zeroblob(handle, index, 0)
            }
            return sqlite3_bind_blob(handle, index, base, Int32(buffer.count), SQLITE_TRANSIENT)
        }
        try connection.check(code)
    }

    /**
     Bind `NULL` to a parameter.
     - Parameter index: The index of the parameter, starting at 1
     */
    func bindNull(at index: Int32) throws {
        try connection.check(sqlite3_bind_null(handle, index))
    }

    // MARK: Execution

    /**
     Advance the statement.
     - Returns: `true`, if a row is available, `false` if the statement is done
     - Throws: ``SQLiteStorageError/sqlite(code:message:)``, if the execution fails
     */
    @discardableResult
    func step() throws -> Bool {
        switch sqlite3_step(handle) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        case let code: throw SQLiteStorageError.sqlite(code: code, message: connection.errorMessage)
        }
    }

    // MARK: Columns

    // Column indices start at 0, and are only valid after `step()` returned `true`.
    // SQLite converts values to the requested type if the stored type differs.

    /**
     Check if a column of the current row is `NULL`.
     - Parameter index: The index of the column, starting at 0
     */
    func isNull(at index: Int32) -> Bool {
        sqlite3_column_type(handle, index) == SQLITE_NULL
    }

    /**
     Read a column of the current row as an integer.
     - Parameter index: The index of the column, starting at 0
     */
    func int64(at index: Int32) -> Int64 {
        sqlite3_column_int64(handle, index)
    }

    /**
     Read a column of the current row as an integer, truncated on platforms where `Int` has 32 bits.
     - Parameter index: The index of the column, starting at 0
     */
    func int(at index: Int32) -> Int {
        Int(truncatingIfNeeded: sqlite3_column_int64(handle, index))
    }

    /**
     Read a column of the current row as a floating point value.
     - Parameter index: The index of the column, starting at 0
     */
    func double(at index: Int32) -> Double {
        sqlite3_column_double(handle, index)
    }

    /**
     Read a column of the current row as a UTF-8 string.
     - Parameter index: The index of the column, starting at 0
     - Returns: The string, or an empty string for `NULL`
     */
    func string(at index: Int32) -> String {
        // The pointer must be requested before the byte count
        guard let pointer = sqlite3_column_text(handle, index) else {
            return ""
        }
        let count = Int(sqlite3_column_bytes(handle, index))
        return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
    }

    /**
     Access the bytes of a column of the current row without copying them.
     - Parameter index: The index of the column, starting at 0
     - Parameter body: The closure to access the bytes. The buffer must not escape the closure, since it's owned by SQLite.
     - Returns: The result of `body`
     */
    func withBytes<T>(at index: Int32, _ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
        // The pointer must be requested before the byte count
        let pointer = sqlite3_column_blob(handle, index)
        let count = Int(sqlite3_column_bytes(handle, index))
        return try body(UnsafeRawBufferPointer(start: pointer, count: pointer == nil ? 0 : count))
    }

    /**
     Read a column of the current row as data.
     - Parameter index: The index of the column, starting at 0
     - Returns: A copy of the bytes, or empty data for `NULL`
     */
    func data(at index: Int32) -> Data {
        withBytes(at: index) { Data($0) }
    }
}
