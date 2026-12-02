import Foundation
import SQLite3

/// A thin wrapper over one SQLite connection. Not thread-safe: ``SourceStore`` serialises every use.
final class Connection: @unchecked Sendable {
    enum Value {
        case int(Int64)
        case text(String)
        case blob(Data)
        case null
    }

    struct Row {
        let statement: OpaquePointer

        func int64(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }

        func text(_ column: Int32) -> String? {
            guard let cString = sqlite3_column_text(statement, column) else { return nil }
            return String(cString: cString)
        }

        func blob(_ column: Int32) -> Data? {
            guard let bytes = sqlite3_column_blob(statement, column) else {
                return sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : Data()
            }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
        }
    }

    private let handle: OpaquePointer

    init(path: String) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(path, &handle, flags, nil)
        guard status == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(handle)
            throw SourceStore.Failure.sqlite(code: status, message: message)
        }
        self.handle = handle
        sqlite3_busy_timeout(handle, 5000)
    }

    deinit { sqlite3_close_v2(handle) }

    /// Runs one or more statements without bindings.
    func execute(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    func run(_ sql: String, _ bindings: [Value]) throws {
        _ = try query(sql, bindings) { _ in () }
    }

    func query<T>(_ sql: String, _ bindings: [Value] = [], _ map: (Row) throws -> T) throws -> [T] {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
        guard let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        for (index, value) in bindings.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .int(let int): try check(sqlite3_bind_int64(statement, position, int))
            case .text(let text): try check(sqlite3_bind_text(statement, position, text, -1, Self.transient))
            case .blob(let data):
                try check(
                    data.withUnsafeBytes {
                        sqlite3_bind_blob(statement, position, $0.baseAddress, Int32($0.count), Self.transient)
                    })
            case .null: try check(sqlite3_bind_null(statement, position))
            }
        }
        var rows: [T] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { try check(status); break }
            rows.append(try map(Row(statement: statement)))
        }
        return rows
    }

    private func check(_ status: Int32) throws {
        guard status == SQLITE_OK || status == SQLITE_DONE || status == SQLITE_ROW else {
            throw SourceStore.Failure.sqlite(code: status, message: String(cString: sqlite3_errmsg(handle)))
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
