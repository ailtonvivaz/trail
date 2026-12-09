import Foundation
import SQLite3
import Testing
import TrailRuntime
import TrailTools
@testable import TrailIOSSimulatorTools

struct IOSSimulatorAppDataReaderTests {
    @Test("App Data discovers and reads UserDefaults and AsyncStorage")
    func readsKeyValueSources() throws {
        try withTemporaryContainer { root in
            let appID = "com.example.fixture"
            let preferences = root.appendingPathComponent("Library/Preferences", isDirectory: true)
            let storage = root.appendingPathComponent("Documents/RCTAsyncLocalStorage_V1", isDirectory: true)
            try FileManager.default.createDirectory(at: preferences, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
            let plist = try PropertyListSerialization.data(
                fromPropertyList: ["enabled": true, "profile": ["name": "Trail"]],
                format: .binary,
                options: 0
            )
            try plist.write(to: preferences.appendingPathComponent("\(appID).plist"))
            try Data(#"{"inline":"value"}"#.utf8).write(
                to: storage.appendingPathComponent("manifest.json")
            )

            let reader = IOSSimulatorAppDataReader(containerURL: root, applicationID: appID)
            let sources = try reader.listSources()
            #expect(Set(sources.sources.map(\.kind)) == [.userDefaults, .asyncStorage])

            let content = try reader.readContent(sourceID: "Library/Preferences/\(appID).plist")
            guard case let .keyValue(groups, _, truncated) = content else {
                Issue.record("Expected key-value App Data")
                return
            }
            #expect(!truncated)
            #expect(groups.flatMap(\.entries).contains { $0.key == "profile.name" && $0.value == "Trail" })
        }
    }

    @Test("SQLite reads exact bounded pages")
    func readsSQLitePages() throws {
        try withTemporaryContainer { root in
            let databaseURL = root.appendingPathComponent("Documents/items.sqlite")
            try FileManager.default.createDirectory(
                at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            var handle: OpaquePointer?
            #expect(sqlite3_open(databaseURL.path, &handle) == SQLITE_OK)
            guard let handle else { return }
            defer { sqlite3_close(handle) }
            #expect(sqlite3_exec(handle, "CREATE TABLE items(id INTEGER, value TEXT);", nil, nil, nil) == SQLITE_OK)
            #expect(sqlite3_exec(handle, "INSERT INTO items VALUES(1,'one'),(2,'two'),(3,'three');", nil, nil, nil) == SQLITE_OK)

            let reader = IOSSimulatorAppDataReader(
                containerURL: root, applicationID: "com.example.fixture"
            )
            let page = try reader.readTable(
                sourceID: "Documents/items.sqlite",
                table: "items",
                offset: 1,
                limit: 1,
                includeInternal: false
            )
            #expect(page.columns == ["id", "value"])
            #expect(page.rows == [["2", "two"]])
            #expect(page.totalRows == 3)
            #expect(page.offset == 1)
        }
    }
}

private func withTemporaryContainer(_ operation: (URL) throws -> Void) throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-app-data-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    try operation(root)
}
