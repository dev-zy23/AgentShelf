import Foundation
import CSQLite

/// Only accessed by NoteStore's actor. SQLite FULLMUTEX also protects initialization/close.
final class SQLiteDatabase {
    private var handle: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let code = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK else {
            if let handle { sqlite3_close(handle) }; handle = nil
            throw NoteError.database(code)
        }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            sqlite3_busy_timeout(handle, 5_000)
            try execute("PRAGMA foreign_keys=ON")
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA synchronous=NORMAL")
            let version = try scalarInt("PRAGMA user_version")
            guard version <= 1 else { throw NoteError.unsupportedSchema(Int32(version)) }
            if version == 0 {
                try transaction {
                    try execute("""
                        CREATE TABLE IF NOT EXISTS notes (
                            id TEXT PRIMARY KEY NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL,
                            source_url TEXT, created_at REAL NOT NULL, updated_at REAL NOT NULL,
                            preview TEXT NOT NULL, search_key TEXT NOT NULL
                        )
                        """)
                    try execute("""
                        CREATE TABLE IF NOT EXISTS follow_ups (
                            id TEXT PRIMARY KEY NOT NULL, note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
                            body TEXT NOT NULL, source_url TEXT, created_at REAL NOT NULL
                        )
                        """)
                    try execute("CREATE INDEX IF NOT EXISTS notes_updated ON notes(updated_at DESC, id)")
                    try execute("CREATE INDEX IF NOT EXISTS follow_ups_note ON follow_ups(note_id, created_at, id)")
                    try execute("PRAGMA user_version=1")
                }
            }
        } catch {
            sqlite3_close(handle); handle = nil
            throw error
        }
    }

    deinit { if let handle { sqlite3_close_v2(handle) } }

    func execute(_ sql: String, _ values: [SQLValue] = []) throws {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW { code = sqlite3_step(statement) }
        guard code == SQLITE_DONE else { throw NoteError.database(code) }
    }

    func query<T>(_ sql: String, _ values: [SQLValue] = [], map: (OpaquePointer) throws -> T) throws -> [T] {
        let statement = try prepare(sql, values)
        defer { sqlite3_finalize(statement) }
        var rows: [T] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return rows }
            guard code == SQLITE_ROW else { throw NoteError.database(code) }
            rows.append(try map(statement))
        }
    }

    func scalarInt(_ sql: String) throws -> Int {
        try query(sql) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
    }

    func transaction<T>(_ operation: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try operation()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// A note and its follow-ups must come from the same WAL snapshot. A write
    /// operation already owns a transaction and can reuse that snapshot.
    func readTransaction<T>(_ operation: () throws -> T) throws -> T {
        if sqlite3_get_autocommit(handle) == 0 { return try operation() }
        try execute("BEGIN DEFERRED")
        do {
            let result = try operation()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func prepare(_ sql: String, _ values: [SQLValue]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw NoteError.database(code) }
        do {
            for (offset, value) in values.enumerated() {
                let index = Int32(offset + 1)
                let bindCode: Int32
                switch value {
                case .text(let text):
                    bindCode = text.withCString { sqlite3_bind_text(statement, index, $0, Int32(text.utf8.count), transient) }
                case .number(let number): bindCode = sqlite3_bind_double(statement, index, number)
                case .integer(let integer): bindCode = sqlite3_bind_int64(statement, index, Int64(integer))
                case .null: bindCode = sqlite3_bind_null(statement, index)
                }
                guard bindCode == SQLITE_OK else { throw NoteError.database(bindCode) }
            }
            return statement
        } catch {
            sqlite3_finalize(statement)
            throw error
        }
    }
}

enum SQLValue {
    case text(String), number(Double), integer(Int), null
    static func optional(_ value: String?) -> SQLValue { value.map(SQLValue.text) ?? .null }
}

func sqlText(_ statement: OpaquePointer, _ index: Int32) -> String {
    guard let pointer = sqlite3_column_text(statement, index) else { return "" }
    let count = Int(sqlite3_column_bytes(statement, index))
    return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
}

func sqlOptionalText(_ statement: OpaquePointer, _ index: Int32) -> String? {
    sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlText(statement, index)
}
