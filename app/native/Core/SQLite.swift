// 系统自带 SQLite 的极薄封装：只包含本程序用到的操作。

import Foundation
import SQLite3

struct SQLiteError: Error, CustomStringConvertible {
    let code: Int32
    let message: String
    var description: String { "SQLite \(code): \(message)" }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class SQLiteStatement {
    fileprivate var handle: OpaquePointer?
    private let database: SQLiteDatabase

    fileprivate init(_ handle: OpaquePointer?, database: SQLiteDatabase) {
        self.handle = handle
        self.database = database
    }

    deinit { sqlite3_finalize(handle) }

    @discardableResult func bind(_ index: Int32, _ value: Int64) -> SQLiteStatement { sqlite3_bind_int64(handle, index, value); return self }
    @discardableResult func bind(_ index: Int32, _ value: Int) -> SQLiteStatement { sqlite3_bind_int64(handle, index, Int64(value)); return self }
    @discardableResult func bind(_ index: Int32, _ value: Double) -> SQLiteStatement { sqlite3_bind_double(handle, index, value); return self }
    @discardableResult func bind(_ index: Int32, _ value: String) -> SQLiteStatement {
        sqlite3_bind_text(handle, index, value, -1, sqliteTransient); return self
    }
    @discardableResult func bind(_ index: Int32, _ value: Data) -> SQLiteStatement {
        _ = value.withUnsafeBytes { sqlite3_bind_blob(handle, index, $0.baseAddress, Int32($0.count), sqliteTransient) }
        return self
    }
    @discardableResult func bindNull(_ index: Int32) -> SQLiteStatement { sqlite3_bind_null(handle, index); return self }
    @discardableResult func bind(_ index: Int32, _ value: Double?) -> SQLiteStatement {
        if let value = value, value.isFinite { return bind(index, value) }
        return bindNull(index)
    }
    @discardableResult func bind(_ index: Int32, _ value: String?) -> SQLiteStatement {
        if let value = value { return bind(index, value) }
        return bindNull(index)
    }

    /// 前进一行；有数据返回 true。
    func step() throws -> Bool {
        let rc = sqlite3_step(handle)
        if rc == SQLITE_ROW { return true }
        if rc == SQLITE_DONE { return false }
        throw database.error(rc)
    }

    /// 执行不返回数据的语句，并复位以便重复使用。
    func run() throws {
        defer { reset() }
        _ = try step()
    }

    func reset() {
        sqlite3_reset(handle)
        sqlite3_clear_bindings(handle)
    }

    func isNull(_ column: Int32) -> Bool { sqlite3_column_type(handle, column) == SQLITE_NULL }
    func int64(_ column: Int32) -> Int64 { sqlite3_column_int64(handle, column) }
    func double(_ column: Int32) -> Double { sqlite3_column_double(handle, column) }
    func optionalDouble(_ column: Int32) -> Double? { isNull(column) ? nil : sqlite3_column_double(handle, column) }
    func text(_ column: Int32) -> String? { sqlite3_column_text(handle, column).map { String(cString: $0) } }
    func blob(_ column: Int32) -> Data {
        guard let bytes = sqlite3_column_blob(handle, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(handle, column)))
    }
}

final class SQLiteDatabase {
    private(set) var handle: OpaquePointer?
    let path: String

    init(path: String, readOnly: Bool = false, busyTimeoutMs: Int32 = 15_000) throws {
        self.path = path
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK else {
            let failure = error(rc)
            sqlite3_close(handle)
            handle = nil
            throw failure
        }
        sqlite3_busy_timeout(handle, busyTimeoutMs)
    }

    deinit { close() }

    func close() {
        if let handle = handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    fileprivate func error(_ code: Int32) -> SQLiteError {
        SQLiteError(code: code, message: handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "unknown")
    }

    func exec(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &message)
        if rc != SQLITE_OK {
            let text = message.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(message)
            throw SQLiteError(code: rc, message: text)
        }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        var statement: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard rc == SQLITE_OK else { throw error(rc) }
        return SQLiteStatement(statement, database: self)
    }

    /// 单值查询；没有行或为空时返回 nil。
    func scalarInt(_ sql: String) -> Int64? {
        guard let statement = try? prepare(sql), (try? statement.step()) == true, !statement.isNull(0) else { return nil }
        return statement.int64(0)
    }

    func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try body()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(handle) }
    var changes: Int { Int(sqlite3_changes(handle)) }

    func tableExists(_ name: String) -> Bool {
        guard let statement = try? prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?") else { return false }
        statement.bind(1, name)
        return (try? statement.step()) == true
    }

    func columns(of table: String) -> [String] {
        guard let statement = try? prepare("PRAGMA table_info(\(table))") else { return [] }
        var out: [String] = []
        while (try? statement.step()) == true { if let name = statement.text(1) { out.append(name) } }
        return out
    }
}
