import Foundation
import TrailLogging
import SQLite3
import TrailRuntime
import TrailTools

enum IOSSimulatorSQLiteKind: Sendable {
    case sqlite
    case room
    case coreData
}

struct IOSSimulatorSQLiteReader {
    private static let internalTables: Set<String> = [
        "android_metadata", "room_master_table", "sqlite_sequence",
        "Z_METADATA", "Z_MODELCACHE", "Z_PRIMARYKEY",
    ]
    private static let coreDataInternalColumns: Set<String> = ["Z_PK", "Z_ENT", "Z_OPT"]

    static func isSQLiteFile(_ url: URL) -> Bool {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer {
                do {
                    try handle.close()
                } catch {
                    AppDataNativeLog.reader.debug(
                        "Could not close SQLite header handle at \(url.path, privacy: .private); cause=\(error: error)"
                    )
                }
            }
            let header = try handle.read(upToCount: 16) ?? Data()
            return header.starts(with: Data("SQLite format 3\0".utf8))
        } catch {
            AppDataNativeLog.reader.debug(
                "Could not inspect SQLite header at \(url.path, privacy: .private); cause=\(error: error)"
            )
            return false
        }
    }

    static func classify(_ database: SQLiteReadOnlyDatabase) throws -> IOSSimulatorSQLiteKind {
        let names = Set(try database.textColumn(
            "SELECT name FROM sqlite_master WHERE type = 'table'"
        ))
        if names.contains("Z_METADATA") { return .coreData }
        if names.contains("room_master_table") { return .room }
        return .sqlite
    }

    static func sourceKind(_ kind: IOSSimulatorSQLiteKind) -> AppDataSourceKind {
        switch kind {
        case .sqlite: .sqlite
        case .room: .room
        case .coreData: .coreData
        }
    }

    static func sourceLabel(_ kind: IOSSimulatorSQLiteKind) -> String {
        switch kind {
        case .sqlite: "SQLite"
        case .room: "Room"
        case .coreData: "CoreData"
        }
    }

    static func tableMetadata(
        database: SQLiteReadOnlyDatabase,
        kind: IOSSimulatorSQLiteKind
    ) throws -> (tables: [AppDataTable], truncated: Bool) {
        let names = try database.textColumn(
            "SELECT name FROM sqlite_master "
                + "WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' "
                + "ORDER BY name"
        )
        let retained = names.prefix(AppDataLimits.maximumTables)
        var tables: [AppDataTable] = []
        tables.reserveCapacity(retained.count)
        for (index, name) in retained.enumerated() {
            if index.isMultiple(of: 32) { try Task.checkCancellation() }
            let count = try database.scalarInt64(
                "SELECT COUNT(*) FROM \(quoteIdentifier(name))"
            )
            tables.append(AppDataTable(
                name: kind == .coreData ? prettifyCoreDataTable(name) : name,
                rowCount: count,
                isInternal: internalTables.contains(name)
            ))
        }
        return (tables, names.count > retained.count)
    }

    static func readPage(
        database: SQLiteReadOnlyDatabase,
        kind: IOSSimulatorSQLiteKind,
        table requestedTable: String,
        offset: Int,
        limit: Int,
        includeInternal: Bool
    ) throws -> AppDataTablePage {
        let names = try database.textColumn(
            "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"
        )
        let exact = names.first(where: { $0 == requestedTable })
        let actual = exact ?? names.first(where: {
            kind == .coreData && prettifyCoreDataTable($0) == requestedTable
        })
        guard let actual else {
            throw TrailError(
                code: .targetNotFound,
                message: "The requested App Data table does not exist.",
                details: [.init(key: "table", value: requestedTable)]
            )
        }

        let quoted = quoteIdentifier(actual)
        let totalRows = try database.scalarInt64("SELECT COUNT(*) FROM \(quoted)")
        let allColumns = try database.textColumn("PRAGMA table_info(\(quoted))", index: 1)
        let isCoreDataPayload = kind == .coreData && !internalTables.contains(actual)
        let visibleColumns = isCoreDataPayload && !includeInternal
            ? allColumns.filter { !coreDataInternalColumns.contains($0) }
            : allColumns
        guard visibleColumns.count <= AppDataLimits.maximumColumns else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The App Data table has more columns than the supported bound.",
                details: [.init(key: "table", value: requestedTable)]
            )
        }

        let rawRows: [[SQLiteCell]]
        if visibleColumns.isEmpty {
            let count = max(0, min(limit, Int(clamping: totalRows) - min(offset, Int(clamping: totalRows))))
            rawRows = Array(repeating: [], count: count)
        } else {
            let selection = visibleColumns.map(quoteIdentifier).joined(separator: ", ")
            rawRows = try database.rows(
                "SELECT \(selection) FROM \(quoted) LIMIT \(limit) OFFSET \(offset)"
            )
        }

        var anyTruncated = false
        let rows = rawRows.map { row in
            row.map { cell in
                let rendered = render(cell)
                if rendered.truncated { anyTruncated = true }
                return rendered.value
            }
        }
        let columns = isCoreDataPayload
            ? visibleColumns.map(prettifyCoreDataColumn)
            : visibleColumns
        return AppDataTablePage(
            columns: columns,
            rows: rows,
            totalRows: totalRows,
            offset: offset,
            truncated: anyTruncated
        )
    }

    static func prettifyCoreDataTable(_ name: String) -> String {
        guard !internalTables.contains(name),
              name.first == "Z",
              !name.hasPrefix("Z_"),
              name.dropFirst().allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "_") })
        else { return name }
        let bare = String(name.dropFirst()).lowercased()
        return bare.prefix(1).uppercased() + bare.dropFirst()
    }

    static func prettifyCoreDataColumn(_ name: String) -> String {
        guard !coreDataInternalColumns.contains(name),
              name.first == "Z",
              !name.hasPrefix("Z_"),
              name.dropFirst().allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "_") })
        else { return name }
        return String(name.dropFirst()).lowercased()
    }

    private static func quoteIdentifier(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private static func render(_ cell: SQLiteCell) -> (value: String, truncated: Bool) {
        let value: String = switch cell {
        case .null: "NULL"
        case let .integer(number): String(number)
        case let .real(number): String(number)
        case let .text(text): text
        case let .blob(data):
            "0x\(data.prefix(32).map { String(format: "%02x", $0) }.joined())"
                + (data.count > 32 ? "…" : "") + " (\(data.count) bytes)"
        }
        return AppDataTextLimit.truncate(value)
    }
}

enum SQLiteCell {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

final class SQLiteReadOnlyDatabase {
    private var handle: OpaquePointer?

    init(path: String) throws {
        var database: OpaquePointer?
        let status = sqlite3_open_v2(
            path,
            &database,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,
            nil
        )
        guard status == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let database { sqlite3_close(database) }
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not open the App Data database read-only.",
                retryable: true,
                details: [.init(key: "cause", value: message)]
            )
        }
        handle = database
        sqlite3_busy_timeout(database, 2_000)
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    func scalarInt64(_ sql: String) throws -> Int64 {
        let result = try rows(sql)
        guard case let .integer(value)? = result.first?.first else {
            throw databaseError("Expected one integer result.")
        }
        return value
    }

    func textColumn(_ sql: String, index: Int = 0) throws -> [String] {
        try rows(sql).map { row in
            guard row.indices.contains(index), case let .text(value) = row[index] else {
                throw databaseError("Expected a text column.")
            }
            return value
        }
    }

    func rows(_ sql: String) throws -> [[SQLiteCell]] {
        guard let handle else { throw databaseError("Database is closed.") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
              let statement
        else {
            throw databaseError(String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }

        var result: [[SQLiteCell]] = []
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return result }
            guard status == SQLITE_ROW else {
                throw databaseError(String(cString: sqlite3_errmsg(handle)))
            }
            let columnCount = Int(sqlite3_column_count(statement))
            var row: [SQLiteCell] = []
            row.reserveCapacity(columnCount)
            for index in 0 ..< columnCount {
                let column = Int32(index)
                switch sqlite3_column_type(statement, column) {
                case SQLITE_NULL:
                    row.append(.null)
                case SQLITE_INTEGER:
                    row.append(.integer(sqlite3_column_int64(statement, column)))
                case SQLITE_FLOAT:
                    row.append(.real(sqlite3_column_double(statement, column)))
                case SQLITE_TEXT:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    let bytes = sqlite3_column_text(statement, column)
                    row.append(.text(bytes.map { String(decoding: UnsafeBufferPointer(start: $0, count: count), as: UTF8.self) } ?? ""))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    if count == 0 {
                        row.append(.blob(Data()))
                    } else if let bytes = sqlite3_column_blob(statement, column) {
                        row.append(.blob(Data(bytes: bytes, count: count)))
                    } else {
                        row.append(.blob(Data()))
                    }
                default:
                    throw databaseError("SQLite returned an unsupported cell type.")
                }
            }
            result.append(row)
        }
    }

    private func databaseError(_ cause: String) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "Could not read the App Data database.",
            retryable: true,
            details: [.init(key: "cause", value: cause)]
        )
    }
}

enum AppDataTextLimit {
    static func truncate(_ value: String) -> (value: String, truncated: Bool) {
        let data = Data(value.utf8)
        guard data.count > AppDataLimits.maximumCellBytes else { return (value, false) }
        let suffix = Data("…".utf8)
        var prefix = Data(data.prefix(AppDataLimits.maximumCellBytes - suffix.count))
        while String(data: prefix, encoding: .utf8) == nil, !prefix.isEmpty {
            prefix.removeLast()
        }
        return ((String(data: prefix, encoding: .utf8) ?? "") + "…", true)
    }
}

enum AppDataNativeLog {
    static let reader = TrailLogger(.ios, "app-data")
}
