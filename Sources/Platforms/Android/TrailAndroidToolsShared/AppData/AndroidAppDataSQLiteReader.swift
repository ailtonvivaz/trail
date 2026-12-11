import Foundation
#if canImport(SQLite3)
    import SQLite3

    /// Apple platforms ship SQLite with the SDK.
    private let hostSQLiteAvailable = true
#elseif canImport(CTrailSQLite)
    import CTrailSQLite

    /// Off Apple platforms SQLite is the system's `libsqlite3.so.0`, loaded at run time.
    private let hostSQLiteAvailable = trail_sqlite_api() != nil
#endif
import TrailRuntime
import TrailTools

enum AndroidAppDataSQLiteKind: Sendable, Hashable {
    case sqlite
    case room
}

enum AndroidAppDataSQLiteCell {
    case null
    case integer(Int64)
    case real(Double)
    case text(String, truncated: Bool)
    case blob(Data, totalBytes: Int)
}

#if canImport(SQLite3) || canImport(CTrailSQLite)
    enum AndroidAppDataSQLiteReader {
        static let isAvailable = hostSQLiteAvailable

        private static let internalTables: Set<String> = [
            "android_metadata", "room_master_table", "sqlite_sequence",
        ]

        static func hasSQLiteHeader(_ data: Data) -> Bool {
            data.prefix(16) == Data("SQLite format 3\0".utf8)
        }

        static func classify(_ database: AndroidAppDataSQLiteDatabase) throws
            -> AndroidAppDataSQLiteKind
        {
            let names = try Set(database.textColumn(
                "SELECT name FROM sqlite_master WHERE type = 'table' LIMIT \(AppDataLimits.maximumTables + 1)",
            ))
            return names.contains("room_master_table") ? .room : .sqlite
        }

        static func tableMetadata(
            database: AndroidAppDataSQLiteDatabase,
        ) throws -> (tables: [AppDataTable], truncated: Bool) {
            let names = try database.textColumn(
                "SELECT name FROM sqlite_master "
                    + "WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' "
                    + "ORDER BY name LIMIT \(AppDataLimits.maximumTables + 1)",
            )
            // Metadata must only advertise table names that a subsequent
            // AppDataReadTableRequest can represent verbatim.
            let validNames = names.filter(isRequestableTableName)
            let retained = validNames.prefix(AppDataLimits.maximumTables)
            var tables: [AppDataTable] = []
            tables.reserveCapacity(retained.count)
            for (index, name) in retained.enumerated() {
                if index.isMultiple(of: 32) { try Task.checkCancellation() }
                let rowCount = try database.scalarInt64(
                    "SELECT COUNT(*) FROM \(quoteIdentifier(name))",
                )
                tables.append(AppDataTable(
                    name: name,
                    rowCount: rowCount,
                    isInternal: isInternalTable(name),
                ))
            }
            return (
                tables,
                names.count != validNames.count || validNames.count > retained.count,
            )
        }

        static func readAsyncStorage(
            database: AndroidAppDataSQLiteDatabase,
        ) throws -> AppDataContent {
            let tables = try Set(database.textColumn(
                "SELECT name FROM sqlite_master WHERE type = 'table' "
                    + "LIMIT \(AppDataLimits.maximumTables + 1)",
            ))
            guard tables.contains("catalystLocalStorage") else {
                throw TrailError(
                    code: .targetNotFound,
                    message: "The Android AsyncStorage database does not contain catalystLocalStorage.",
                    details: [.init(key: "table", value: "catalystLocalStorage")],
                )
            }
            let rawRows = try database.rows(
                "SELECT key, value FROM catalystLocalStorage "
                    + "ORDER BY key LIMIT \(AppDataLimits.maximumEntriesPerGroup + 1)",
            )
            var entries: [AppDataEntry] = []
            entries.reserveCapacity(min(rawRows.count, AppDataLimits.maximumEntriesPerGroup))
            var truncated = rawRows.count > AppDataLimits.maximumEntriesPerGroup
            for row in rawRows.prefix(AppDataLimits.maximumEntriesPerGroup) {
                guard row.count == 2 else { continue }
                let key = render(row[0])
                guard key.value.utf8.count <= AppDataLimits.maximumNameBytes else {
                    truncated = true
                    continue
                }
                let value = render(row[1])
                entries.append(AppDataEntry(
                    key: key.value,
                    value: value.value,
                    type: "string",
                    truncated: value.truncated,
                ))
                truncated = truncated || key.truncated || value.truncated
            }
            return .keyValue(
                groups: [AppDataGroup(name: "RKStorage", entries: entries, truncated: truncated)],
                note: nil,
                truncated: truncated,
            )
        }

        static func readPage(
            database: AndroidAppDataSQLiteDatabase,
            table requestedTable: String,
            offset: Int,
            limit: Int,
            includeInternal: Bool,
        ) throws -> AppDataTablePage {
            guard offset >= 0,
                  (1 ... AppDataLimits.maximumPageLimit).contains(limit),
                  isRequestableTableName(requestedTable)
            else {
                throw TrailError(
                    code: .invalidArgument,
                    message: "The Android App Data table page request is outside the supported bounds.",
                )
            }
            let names = try database.textColumn(
                "SELECT name FROM sqlite_master WHERE type = 'table' "
                    + "ORDER BY name LIMIT \(AppDataLimits.maximumTables + 1)",
            )
            guard let actual = names.first(where: { $0 == requestedTable }) else {
                throw TrailError(
                    code: .targetNotFound,
                    message: "The requested Android App Data table does not exist.",
                    details: [.init(key: "table", value: requestedTable)],
                )
            }
            guard includeInternal || !isInternalTable(actual) else {
                throw TrailError(
                    code: .forbidden,
                    message: "Reading an Android App Data internal table requires explicit opt-in.",
                    details: [.init(key: "table", value: requestedTable)],
                )
            }

            let quoted = quoteIdentifier(actual)
            let totalRows = try database.scalarInt64("SELECT COUNT(*) FROM \(quoted)")
            let columns = try database.textColumn("PRAGMA table_info(\(quoted))", index: 1)
            guard columns.count <= AppDataLimits.maximumColumns,
                  columns.allSatisfy({ $0.utf8.count <= AppDataLimits.maximumNameBytes })
            else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "The Android App Data table exceeds the supported column bound.",
                    details: [.init(key: "table", value: requestedTable)],
                )
            }

            let rawRows: [[AndroidAppDataSQLiteCell]]
            if columns.isEmpty {
                rawRows = []
            } else {
                let selection = columns.map(quoteIdentifier).joined(separator: ", ")
                rawRows = try database.rows(
                    "SELECT \(selection) FROM \(quoted) LIMIT \(limit) OFFSET \(offset)",
                )
            }
            var truncated = false
            let rows = rawRows.map { row in
                row.map { cell in
                    let rendered = render(cell)
                    truncated = truncated || rendered.truncated
                    return rendered.value
                }
            }
            return AppDataTablePage(
                columns: columns,
                rows: rows,
                totalRows: totalRows,
                offset: offset,
                truncated: truncated,
            )
        }

        private static func quoteIdentifier(_ value: String) -> String {
            "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
        }

        private static func isInternalTable(_ value: String) -> Bool {
            internalTables.contains(value) || value.hasPrefix("sqlite_")
        }

        private static func isRequestableTableName(_ value: String) -> Bool {
            !value.isEmpty
                && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
                && value.utf8.count <= 255
                && value.unicodeScalars.allSatisfy {
                    !CharacterSet.controlCharacters.contains($0)
                }
        }

        private static func render(
            _ cell: AndroidAppDataSQLiteCell,
        ) -> (value: String, truncated: Bool) {
            switch cell {
            case .null:
                return ("NULL", false)
            case let .integer(number):
                return (String(number), false)
            case let .real(number):
                return (String(number), false)
            case let .text(text, wasTruncated):
                let bounded = AndroidAppDataTextLimit.truncate(text)
                return (bounded.value, wasTruncated || bounded.truncated)
            case let .blob(data, totalBytes):
                let value = "0x\(data.map { String(format: "%02x", $0) }.joined())"
                    + (totalBytes > data.count ? "…" : "") + " (\(totalBytes) bytes)"
                return AndroidAppDataTextLimit.truncate(value)
            }
        }
    }

    final class AndroidAppDataSQLiteDatabase {
        private var handle: OpaquePointer?

        init(path: String) throws {
            var database: OpaquePointer?
            let status = sqlite3_open_v2(
                path,
                &database,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX,
                nil,
            )
            guard status == SQLITE_OK, let database else {
                let cause = database.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
                if let database { sqlite3_close(database) }
                throw Self.databaseError("Could not open the snapshot: \(cause)")
            }
            handle = database
            sqlite3_busy_timeout(database, 2000)
            _ = sqlite3_limit(
                database,
                SQLITE_LIMIT_LENGTH,
                Int32(AppDataLimits.maximumFileBytes),
            )
            sqlite3_progress_handler(database, 1000, { _ in
                Task.isCancelled ? 1 : 0
            }, nil)
            guard sqlite3_exec(database, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else {
                let cause = String(cString: sqlite3_errmsg(database))
                sqlite3_close(database)
                handle = nil
                throw Self.databaseError("Could not enforce query-only mode: \(cause)")
            }
        }

        deinit {
            if let handle { sqlite3_close(handle) }
        }

        func scalarInt64(_ sql: String) throws -> Int64 {
            let result = try rows(sql)
            guard case let .integer(value)? = result.first?.first else {
                throw Self.databaseError("Expected one integer result.")
            }
            return value
        }

        func textColumn(_ sql: String, index: Int = 0) throws -> [String] {
            try rows(sql).map { row in
                guard row.indices.contains(index), case let .text(value, _) = row[index] else {
                    throw Self.databaseError("Expected one text column.")
                }
                return value
            }
        }

        func rows(_ sql: String) throws -> [[AndroidAppDataSQLiteCell]] {
            guard let handle else { throw Self.databaseError("Database is closed.") }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement
            else {
                throw Self.databaseError(String(cString: sqlite3_errmsg(handle)))
            }
            defer { sqlite3_finalize(statement) }

            var result: [[AndroidAppDataSQLiteCell]] = []
            while true {
                try Task.checkCancellation()
                let status = sqlite3_step(statement)
                if status == SQLITE_DONE { return result }
                if status == SQLITE_INTERRUPT {
                    try Task.checkCancellation()
                }
                guard status == SQLITE_ROW else {
                    throw Self.databaseError(String(cString: sqlite3_errmsg(handle)))
                }
                let count = Int(sqlite3_column_count(statement))
                var row: [AndroidAppDataSQLiteCell] = []
                row.reserveCapacity(count)
                for index in 0 ..< count {
                    let column = Int32(index)
                    switch sqlite3_column_type(statement, column) {
                    case SQLITE_NULL:
                        row.append(.null)
                    case SQLITE_INTEGER:
                        row.append(.integer(sqlite3_column_int64(statement, column)))
                    case SQLITE_FLOAT:
                        row.append(.real(sqlite3_column_double(statement, column)))
                    case SQLITE_TEXT:
                        let byteCount = Int(sqlite3_column_bytes(statement, column))
                        let bytes = sqlite3_column_text(statement, column)
                        let text = bytes.map {
                            Self.boundedText(bytes: $0, byteCount: byteCount)
                        } ?? ("", false)
                        row.append(.text(text.0, truncated: text.1))
                    case SQLITE_BLOB:
                        let byteCount = Int(sqlite3_column_bytes(statement, column))
                        if byteCount > 0, let bytes = sqlite3_column_blob(statement, column) {
                            row.append(.blob(
                                Data(bytes: bytes, count: min(byteCount, 32)),
                                totalBytes: byteCount,
                            ))
                        } else {
                            row.append(.blob(Data(), totalBytes: 0))
                        }
                    default:
                        throw Self.databaseError("SQLite returned an unsupported cell type.")
                    }
                }
                result.append(row)
            }
        }

        private static func databaseError(_ cause: String) -> TrailError {
            TrailError(
                code: .capabilityUnavailable,
                message: "Could not read the Android App Data SQLite snapshot.",
                details: [.init(key: "cause", value: cause)],
            )
        }

        private static func boundedText(
            bytes: UnsafePointer<UInt8>,
            byteCount: Int,
        ) -> (String, Bool) {
            guard byteCount > AppDataLimits.maximumCellBytes else {
                return (
                    String(decoding: UnsafeBufferPointer(start: bytes, count: byteCount), as: UTF8.self),
                    false,
                )
            }
            let suffix = Data("…".utf8)
            var prefix = Data(bytes: bytes, count: AppDataLimits.maximumCellBytes - suffix.count)
            while String(data: prefix, encoding: .utf8) == nil, !prefix.isEmpty {
                prefix.removeLast()
            }
            return ((String(data: prefix, encoding: .utf8) ?? "") + "…", true)
        }
    }
#else
    enum AndroidAppDataSQLiteReader {
        static let isAvailable = false

        static func hasSQLiteHeader(_: Data) -> Bool { false }

        static func classify(_: AndroidAppDataSQLiteDatabase) throws -> AndroidAppDataSQLiteKind {
            throw unavailable()
        }

        static func tableMetadata(
            database _: AndroidAppDataSQLiteDatabase,
        ) throws -> (tables: [AppDataTable], truncated: Bool) {
            throw unavailable()
        }

        static func readAsyncStorage(
            database _: AndroidAppDataSQLiteDatabase,
        ) throws -> AppDataContent {
            throw unavailable()
        }

        static func readPage(
            database _: AndroidAppDataSQLiteDatabase,
            table _: String,
            offset _: Int,
            limit _: Int,
            includeInternal _: Bool,
        ) throws -> AppDataTablePage {
            throw unavailable()
        }

        private static func unavailable() -> TrailError {
            TrailError(
                code: .capabilityUnavailable,
                message: "This Trail host does not provide read-only SQLite support for Android App Data.",
            )
        }
    }

    final class AndroidAppDataSQLiteDatabase {
        init(path _: String) throws {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Trail host does not provide read-only SQLite support for Android App Data.",
            )
        }
    }
#endif
