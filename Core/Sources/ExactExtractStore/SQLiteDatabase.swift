import Foundation
import SQLite3

/// Everything the store can fail with.
public enum StoreError: Error, Equatable {
    /// SQLite returned an error. `code` is the raw result code.
    case sqlite(code: Int32, message: String)
    /// The file exists but its schema is newer than this build understands.
    /// Refusing is deliberate — an old binary writing a new schema corrupts it.
    case schemaTooNew(found: Int32, supported: Int32)
    /// A row held a value the model cannot represent.
    case corruptRow(String)
}

/// `SQLITE_TRANSIENT` is a macro, so it does not survive into Swift. Without
/// it, SQLite keeps a pointer to a Swift buffer that has already been freed by
/// the time the statement runs — a use-after-free that usually looks like
/// randomly corrupted text rather than a crash.
private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A minimal SQLite wrapper: open, prepare, bind, step, close.
///
/// Deliberately small. It exists because the C API is easy to use incorrectly
/// in ways that fail silently — an unfinalised statement leaks and holds a
/// write lock, an unchecked result code loses the error, a bound `String` dies
/// before the step. It is not trying to be a query builder.
///
/// Not thread-safe on its own; ``ShotStore`` is an actor and owns the only
/// reference.
final class SQLiteDatabase {

    private var handle: OpaquePointer?

    /// Where the database lives.
    enum Location {
        case file(URL)
        /// A private in-memory database. Used by tests, so they neither touch
        /// the filesystem nor leak state between cases.
        case memory
    }

    init(_ location: Location) throws {
        let path: String
        switch location {
        case .file(let url): path = url.path
        case .memory: path = ":memory:"
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(path, &handle, flags, nil)
        guard result == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close_v2(handle)
            throw StoreError.sqlite(code: result, message: message)
        }
        self.handle = handle
        // Foreign keys are OFF by default in SQLite, which would silently let
        // samples outlive the shot they belong to.
        try execute("PRAGMA foreign_keys = ON")
        // WAL survives a crash mid-write without taking the file with it. A
        // shot log the app loses on a force-quit is worse than useless.
        try execute("PRAGMA journal_mode = WAL")
        // Without this, a second writer fails *immediately* with SQLITE_BUSY
        // ("database is locked") rather than waiting for the first to finish.
        // WAL lets readers and one writer coexist; it does not make two writers
        // safe, and the default busy timeout is zero.
        //
        // Found by the app tests, which open several stores at once and lost a
        // shot to it — but the production shape is the same and worse: the one
        // write this app makes is a finished shot, at the moment a shot ends,
        // which is exactly when the history screen may be reading. Losing that
        // write means losing the shot, and the failure surfaces as a storeError
        // long after the coffee is gone.
        //
        // Five seconds is far longer than any write here takes; it is a
        // ceiling on pathological contention, not an expected wait.
        try execute("PRAGMA busy_timeout = 5000")
    }

    deinit {
        sqlite3_close_v2(handle)
    }

    func close() {
        sqlite3_close_v2(handle)
        handle = nil
    }

    // MARK: Statements

    /// Run one or more statements with no results and no parameters.
    func execute(_ sql: String) throws {
        var error: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &error)
        guard result == SQLITE_OK else {
            let message = error.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(error)
            throw StoreError.sqlite(code: result, message: message)
        }
    }

    /// Prepare a statement, hand it to `body`, and always finalise it.
    ///
    /// The `defer` is the point: an early `throw` that skipped
    /// `sqlite3_finalize` would leak the statement and hold a write lock open
    /// for the life of the process.
    func withStatement<T>(_ sql: String, _ body: (Statement) throws -> T) throws -> T {
        var raw: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &raw, nil)
        guard result == SQLITE_OK, let raw else {
            throw error(result)
        }
        defer { sqlite3_finalize(raw) }
        return try body(Statement(raw: raw, database: self))
    }

    /// Run `body` inside a transaction, rolling back if it throws.
    ///
    /// A shot is one unit: its row and all of its samples land together or not
    /// at all. A half-written shot would read back as a truncated one, which is
    /// worse than a missing one because nothing marks it as wrong.
    func inTransaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    var lastInsertedID: Int64 { sqlite3_last_insert_rowid(handle) }

    func error(_ code: Int32) -> StoreError {
        .sqlite(code: code, message: String(cString: sqlite3_errmsg(handle)))
    }

    /// One prepared statement.
    struct Statement {
        let raw: OpaquePointer
        let database: SQLiteDatabase

        // Parameter indices are 1-based in SQLite; column indices are 0-based.
        // Mixing them up is the classic bug here, so the two are never named
        // the same thing.

        func bind(_ value: Int64, at index: Int32) throws {
            try check(sqlite3_bind_int64(raw, index, value))
        }

        func bind(_ value: Double, at index: Int32) throws {
            try check(sqlite3_bind_double(raw, index, value))
        }

        func bind(_ value: Bool, at index: Int32) throws {
            try check(sqlite3_bind_int64(raw, index, value ? 1 : 0))
        }

        func bind(_ value: String, at index: Int32) throws {
            try check(sqlite3_bind_text(raw, index, value, -1, transient))
        }

        func bind(_ value: Int, at index: Int32) throws {
            try check(sqlite3_bind_int64(raw, index, Int64(value)))
        }

        // The optional overloads all bind SQL NULL rather than a sentinel.
        // added a lot of genuinely-absent columns — an unrated shot
        // with no bean is the normal case — and "absent" has to stay
        // distinguishable from "zero" or "empty string" for any of them to
        // mean anything to a later fit.

        func bind(_ value: Double?, at index: Int32) throws {
            if let value { try bind(value, at: index) } else { try bindNull(at: index) }
        }

        func bind(_ value: Int64?, at index: Int32) throws {
            if let value { try bind(value, at: index) } else { try bindNull(at: index) }
        }

        func bind(_ value: Int?, at index: Int32) throws {
            if let value { try bind(value, at: index) } else { try bindNull(at: index) }
        }

        func bind(_ value: String?, at index: Int32) throws {
            if let value { try bind(value, at: index) } else { try bindNull(at: index) }
        }

        func bind(_ value: [UInt8], at index: Int32) throws {
            if value.isEmpty {
                try check(sqlite3_bind_zeroblob(raw, index, 0))
            } else {
                try value.withUnsafeBytes { buffer in
                    try check(
                        sqlite3_bind_blob(raw, index, buffer.baseAddress, Int32(buffer.count),
                            transient))
                }
            }
        }

        /// Binds NULL for `nil`, matching ``optionalBlob(_:)`` on the way back
        /// out. An empty array still binds a zero-length blob, so "no photo"
        /// and "an empty photo" stay distinguishable in both directions.
        func bind(_ value: [UInt8]?, at index: Int32) throws {
            if let value { try bind(value, at: index) } else { try bindNull(at: index) }
        }

        func bindNull(at index: Int32) throws {
            try check(sqlite3_bind_null(raw, index))
        }

        /// Advance one row. Returns false when the result set is exhausted.
        func step() throws -> Bool {
            let result = sqlite3_step(raw)
            switch result {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw database.error(result)
            }
        }

        /// Run a statement expected to produce no rows.
        func run() throws {
            _ = try step()
        }

        /// Rewind so the statement can be re-bound and run again.
        ///
        /// Reusing one prepared statement across many rows is the difference
        /// between a save that is imperceptible and one that stutters the UI:
        /// a long shot is hundreds of samples, and re-preparing per row parses
        /// the SQL every time.
        func reset() throws {
            try check(sqlite3_reset(raw))
            try check(sqlite3_clear_bindings(raw))
        }

        func int64(_ column: Int32) -> Int64 { sqlite3_column_int64(raw, column) }
        func double(_ column: Int32) -> Double { sqlite3_column_double(raw, column) }
        func bool(_ column: Int32) -> Bool { sqlite3_column_int64(raw, column) != 0 }

        func optionalDouble(_ column: Int32) -> Double? {
            sqlite3_column_type(raw, column) == SQLITE_NULL ? nil : double(column)
        }

        func optionalInt64(_ column: Int32) -> Int64? {
            sqlite3_column_type(raw, column) == SQLITE_NULL ? nil : int64(column)
        }

        func optionalInt(_ column: Int32) -> Int? {
            optionalInt64(column).map(Int.init)
        }

        func string(_ column: Int32) -> String {
            sqlite3_column_text(raw, column).map { String(cString: $0) } ?? ""
        }

        /// Distinguishes SQL NULL from the empty string, which ``string(_:)``
        /// deliberately does not — it collapses both to `""`. For a column
        /// where "not recorded" and "recorded as blank" are different facts,
        /// use this one.
        func optionalString(_ column: Int32) -> String? {
            sqlite3_column_type(raw, column) == SQLITE_NULL ? nil : string(column)
        }

        func blob(_ column: Int32) -> [UInt8] {
            let count = Int(sqlite3_column_bytes(raw, column))
            guard count > 0, let pointer = sqlite3_column_blob(raw, column) else { return [] }
            return [UInt8](UnsafeRawBufferPointer(start: pointer, count: count))
        }

        /// `nil` for a NULL column, as distinct from a zero-length blob.
        ///
        /// The distinction matters for the bean photo: "no photo was
        /// taken" and "a photo was taken and it decoded to nothing" are
        /// different faults, and only the second one is a bug.
        func optionalBlob(_ column: Int32) -> [UInt8]? {
            sqlite3_column_type(raw, column) == SQLITE_NULL ? nil : blob(column)
        }

        // Untyped access, for sync: a row copied column by column
        // keeps exactly what SQLite stored, whatever its type.

        var columnCount: Int32 { sqlite3_column_count(raw) }

        func columnName(_ column: Int32) -> String {
            String(cString: sqlite3_column_name(raw, column))
        }

        func value(_ column: Int32) -> SyncValue {
            switch sqlite3_column_type(raw, column) {
            case SQLITE_INTEGER: return .integer(int64(column))
            case SQLITE_FLOAT: return .real(double(column))
            case SQLITE_TEXT: return .text(string(column))
            case SQLITE_BLOB: return .blob(blob(column))
            default: return .null
            }
        }

        func bind(_ value: SyncValue, at index: Int32) throws {
            switch value {
            case .null: try bindNull(at: index)
            case .integer(let v): try bind(v, at: index)
            case .real(let v): try bind(v, at: index)
            case .text(let v): try bind(v, at: index)
            case .blob(let v): try bind(v, at: index)
            }
        }

        private func check(_ result: Int32) throws {
            guard result == SQLITE_OK else { throw database.error(result) }
        }
    }
}
