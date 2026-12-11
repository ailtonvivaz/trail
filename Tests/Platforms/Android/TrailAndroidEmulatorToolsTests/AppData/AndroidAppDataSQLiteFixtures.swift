// The SQLite fixtures: Apple's SQLite3 module, or the system library through CTrailSQLite off Apple.
#if canImport(SQLite3) || canImport(CTrailSQLite)
    #if canImport(SQLite3)
        import SQLite3
    #else
        import CTrailSQLite
    #endif
    import Foundation

    func createSQLiteFixture(
        at url: URL,
        statements: [String],
        journalModeWAL: Bool = false,
    ) throws -> OpaquePointer {
        var database: OpaquePointer?
        guard sqlite3_open(url.path, &database) == SQLITE_OK, let database else {
            throw AndroidAppDataTestError.sqlite("open")
        }
        do {
            if journalModeWAL {
                try executeSQLite(database, "PRAGMA journal_mode=WAL;")
                try executeSQLite(database, "PRAGMA wal_autocheckpoint=0;")
            }
            for statement in statements {
                try executeSQLite(database, statement)
            }
            return database
        } catch {
            sqlite3_close(database)
            throw error
        }
    }

    func executeSQLite(_ database: OpaquePointer, _ sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(database, sql, nil, nil, &errorMessage)
        guard status == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "unknown"
            if let errorMessage { sqlite3_free(errorMessage) }
            throw AndroidAppDataTestError.sqlite(message)
        }
    }
#endif
