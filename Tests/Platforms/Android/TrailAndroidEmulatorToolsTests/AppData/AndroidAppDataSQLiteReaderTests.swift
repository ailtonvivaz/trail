// Reads SQLite fixtures: Apple's SQLite3 module, or the system library through CTrailSQLite off Apple.
#if canImport(SQLite3) || canImport(CTrailSQLite)
#if canImport(SQLite3)
import SQLite3
#else
import CTrailSQLite
#endif
import Foundation
import Testing
@testable import TrailAndroidToolsShared
import TrailRuntime
import TrailTools

@Suite("Android App Data SQLite reader")
struct AndroidAppDataSQLiteReaderTests {
    @Test("Room metadata and exact bounded pages come from a query-only database")
    func readsRoomMetadataAndPages() throws {
        let directory = try makeAppDataTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("items.db")
        let writable = try createSQLiteFixture(
            at: databaseURL,
            statements: [
                "CREATE TABLE room_master_table(id INTEGER, identity_hash TEXT);",
                "CREATE TABLE items(id INTEGER, value TEXT, payload BLOB);",
                "INSERT INTO items VALUES(1, 'one', X'DEAD');",
                "INSERT INTO items VALUES(2, 'two', NULL);",
                "INSERT INTO items VALUES(3, 'three', X'0102');",
            ],
        )
        sqlite3_close(writable)

        let database = try AndroidAppDataSQLiteDatabase(path: databaseURL.path)
        #expect(try AndroidAppDataSQLiteReader.classify(database) == .room)

        let metadata = try AndroidAppDataSQLiteReader.tableMetadata(database: database)
        #expect(metadata.tables.first(where: { $0.name == "room_master_table" })?.isInternal == true)
        #expect(metadata.tables.first(where: { $0.name == "items" })?.rowCount == 3)

        let page = try AndroidAppDataSQLiteReader.readPage(
            database: database,
            table: "items",
            offset: 1,
            limit: 1,
            includeInternal: false,
        )
        #expect(page.columns == ["id", "value", "payload"])
        #expect(page.rows == [["2", "two", "NULL"]])
        #expect(page.totalRows == 3)
        #expect(page.offset == 1)

        #expect(throws: TrailError.self) {
            try AndroidAppDataSQLiteReader.readPage(
                database: database,
                table: "room_master_table",
                offset: 0,
                limit: 1,
                includeInternal: false,
            )
        }
        let internalPage = try AndroidAppDataSQLiteReader.readPage(
            database: database,
            table: "room_master_table",
            offset: 0,
            limit: 1,
            includeInternal: true,
        )
        #expect(internalPage.columns == ["id", "identity_hash"])
    }

    @Test("SQLite table input is whitelisted against sqlite_master")
    func rejectsUnknownTableInsteadOfInterpolatingIt() throws {
        let directory = try makeAppDataTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("safe.db")
        let writable = try createSQLiteFixture(
            at: databaseURL,
            statements: ["CREATE TABLE safe(value TEXT);"],
        )
        sqlite3_close(writable)
        let database = try AndroidAppDataSQLiteDatabase(path: databaseURL.path)

        do {
            _ = try AndroidAppDataSQLiteReader.readPage(
                database: database,
                table: "safe\"; DROP TABLE safe;--",
                offset: 0,
                limit: 100,
                includeInternal: true,
            )
            Issue.record("An unknown table must be rejected before SQL interpolation")
        } catch let error as TrailError {
            #expect(error.code == .targetNotFound)
        }

        let metadata = try AndroidAppDataSQLiteReader.tableMetadata(database: database)
        #expect(metadata.tables.contains(where: { $0.name == "safe" }))
    }

    @Test("SQLite renders blobs and truncates oversized UTF-8 cells")
    func rendersBoundedCells() throws {
        let directory = try makeAppDataTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("cells.db")
        let large = String(repeating: "x", count: AppDataLimits.maximumCellBytes + 100)
            .replacingOccurrences(of: "'", with: "''")
        let writable = try createSQLiteFixture(
            at: databaseURL,
            statements: [
                "CREATE TABLE cells(value TEXT, payload BLOB);",
                "INSERT INTO cells VALUES('\(large)', X'DEAD');",
            ],
        )
        sqlite3_close(writable)
        let database = try AndroidAppDataSQLiteDatabase(path: databaseURL.path)

        let page = try AndroidAppDataSQLiteReader.readPage(
            database: database,
            table: "cells",
            offset: 0,
            limit: 10,
            includeInternal: false,
        )

        #expect(page.truncated)
        #expect(page.rows.first?.first?.hasSuffix("…") == true)
        #expect(page.rows.first?[0].utf8.count ?? 0 <= AppDataLimits.maximumCellBytes)
        #expect(page.rows.first?[1] == "0xdead (2 bytes)")
    }

    @Test("RKStorage is projected as bounded AsyncStorage key-value data")
    func readsAsyncStorage() throws {
        let directory = try makeAppDataTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("RKStorage")
        let writable = try createSQLiteFixture(
            at: databaseURL,
            statements: [
                "CREATE TABLE catalystLocalStorage(key TEXT PRIMARY KEY, value TEXT);",
                "INSERT INTO catalystLocalStorage VALUES('user', '{\"id\":1}');",
                "INSERT INTO catalystLocalStorage VALUES('flag', 'true');",
            ],
        )
        sqlite3_close(writable)
        let database = try AndroidAppDataSQLiteDatabase(path: databaseURL.path)

        let content = try AndroidAppDataSQLiteReader.readAsyncStorage(database: database)
        guard case let .keyValue(groups, _, truncated) = content else {
            Issue.record("Expected key-value App Data")
            return
        }

        #expect(!truncated)
        #expect(groups.first?.entries.map { "\($0.key)=\($0.value)" } == [
            "flag=true", "user={\"id\":1}",
        ])
    }

    @Test("SQLite snapshot refuses writes")
    func enforcesReadOnly() throws {
        let directory = try makeAppDataTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("bounded.db")
        let writable = try createSQLiteFixture(
            at: databaseURL,
            statements: ["CREATE TABLE values_table(value INTEGER);"],
        )
        sqlite3_close(writable)

        let database = try AndroidAppDataSQLiteDatabase(path: databaseURL.path)
        #expect(throws: TrailError.self) {
            _ = try database.rows("INSERT INTO values_table VALUES(1)")
        }
    }

    @Test("Metadata omits table names that the public request contract cannot round-trip")
    func boundsAdvertisedTableNames() throws {
        let directory = try makeAppDataTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("names.db")
        let longName = String(repeating: "x", count: 256)
        let writable = try createSQLiteFixture(
            at: databaseURL,
            statements: ["CREATE TABLE \"\(longName)\"(value TEXT);"],
        )
        sqlite3_close(writable)
        let database = try AndroidAppDataSQLiteDatabase(path: databaseURL.path)

        let metadata = try AndroidAppDataSQLiteReader.tableMetadata(database: database)

        #expect(metadata.tables.isEmpty)
        #expect(metadata.truncated)
    }

    @Test("SQLite bookkeeping tables require includeInternal opt-in")
    func protectsSQLiteInternalTables() throws {
        let directory = try makeAppDataTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("statistics.db")
        let writable = try createSQLiteFixture(
            at: databaseURL,
            statements: [
                "CREATE TABLE items(id INTEGER PRIMARY KEY, value TEXT);",
                "CREATE INDEX items_value ON items(value);",
                "ANALYZE;",
            ],
        )
        sqlite3_close(writable)
        let database = try AndroidAppDataSQLiteDatabase(path: databaseURL.path)

        #expect(throws: TrailError.self) {
            try AndroidAppDataSQLiteReader.readPage(
                database: database,
                table: "sqlite_stat1",
                offset: 0,
                limit: 1,
                includeInternal: false,
            )
        }
        let page = try AndroidAppDataSQLiteReader.readPage(
            database: database,
            table: "sqlite_stat1",
            offset: 0,
            limit: 1,
            includeInternal: true,
        )
        #expect(page.columns == ["tbl", "idx", "stat"])
    }
}
#endif
