import Foundation
import SQLite3
import Synchronization
import Testing
@testable import TrailIOSSimulator

struct PosterGalleryReaperTests {
    @Test("Only gallery posters are victims; the lock screen's poster and every non-poster live")
    func victimsAreGalleryPostersOnly() throws {
        let world = try World()
        defer { world.remove() }
        let mercury = try world.appex("MercuryPosterExtension", id: "com.apple.MercuryPoster", point: PosterGalleryReaper.extensionPoint)
        let pride = try world.appex("PridePosterExtension", id: "com.apple.PridePoster", point: PosterGalleryReaper.extensionPoint)
        let weather = try world.appex("WeatherPoster", id: "com.apple.WeatherPoster", point: PosterGalleryReaper.extensionPoint)
        let widget = try world.appex("NewsWidget", id: "com.apple.news.widget", point: "com.apple.widgetkit-extension")
        let processes = [
            LaunchdSimGuestProcess(pid: 10, executablePath: mercury),
            LaunchdSimGuestProcess(pid: 11, executablePath: pride),
            LaunchdSimGuestProcess(pid: 12, executablePath: weather),
            LaunchdSimGuestProcess(pid: 13, executablePath: widget),
            LaunchdSimGuestProcess(pid: 14, executablePath: "/System/Library/CoreServices/SpringBoard.app/SpringBoard"),
        ]

        let victims = PosterGalleryReaper.victims(
            processes,
            keep: ["com.apple.MercuryPoster"],
            provider: PosterGalleryReaper.posterProvider
        )

        #expect(victims.map(\.process.pid).sorted() == [11, 12])
        #expect(Set(victims.map(\.bundleID)) == ["com.apple.PridePoster", "com.apple.WeatherPoster"])
    }

    @Test("The lock screen's providers come from PosterBoard's own database")
    func lockScreenProvidersAreRead() throws {
        let world = try World()
        defer { world.remove() }
        try world.posterDatabase(rows: [
            ("A", "com.apple.MercuryPoster", "PRPosterRoleLockScreen"),
            ("B", "com.apple.ClockPoster", "PRPosterRoleAmbient"),
        ])

        let providers = PosterGalleryReaper.lockScreenProviders(dataDirectory: world.data)

        #expect(providers == ["com.apple.MercuryPoster"])
    }

    @Test("Without a readable database nothing is terminated")
    func unreadableDatabaseTouchesNothing() throws {
        let world = try World()
        defer { world.remove() }
        let pride = try world.appex("PridePosterExtension", id: "com.apple.PridePoster", point: PosterGalleryReaper.extensionPoint)
        let terminated = Mutex<[Int32]>([])
        let reaper = PosterGalleryReaper(
            deviceDataDirectory: { _ in world.data },
            processes: { _ in [LaunchdSimGuestProcess(pid: 11, executablePath: pride)] },
            terminate: { process in terminated.withLock { $0.append(process.pid) }; return true }
        )

        #expect(reaper.reap(udid: "SIM").isEmpty)
        #expect(terminated.withLock { $0 }.isEmpty)
    }

    @Test("A lock screen with no poster recorded yet terminates nothing")
    func emptyLockScreenTouchesNothing() throws {
        let world = try World()
        defer { world.remove() }
        try world.posterDatabase(rows: [("B", "com.apple.ClockPoster", "PRPosterRoleAmbient")])
        let pride = try world.appex("PridePosterExtension", id: "com.apple.PridePoster", point: PosterGalleryReaper.extensionPoint)
        let terminated = Mutex<[Int32]>([])
        let reaper = PosterGalleryReaper(
            deviceDataDirectory: { _ in world.data },
            processes: { _ in [LaunchdSimGuestProcess(pid: 11, executablePath: pride)] },
            terminate: { process in terminated.withLock { $0.append(process.pid) }; return true }
        )

        #expect(reaper.reap(udid: "SIM").isEmpty)
        #expect(terminated.withLock { $0 }.isEmpty)
    }

    @Test("A booted device has its gallery posters terminated and reported")
    func reapTerminatesTheGallery() throws {
        let world = try World()
        defer { world.remove() }
        try world.posterDatabase(rows: [("A", "com.apple.MercuryPoster", "PRPosterRoleLockScreen")])
        let mercury = try world.appex("MercuryPosterExtension", id: "com.apple.MercuryPoster", point: PosterGalleryReaper.extensionPoint)
        let pride = try world.appex("PridePosterExtension", id: "com.apple.PridePoster", point: PosterGalleryReaper.extensionPoint)
        let terminated = Mutex<[Int32]>([])
        let reaper = PosterGalleryReaper(
            deviceDataDirectory: { _ in world.data },
            processes: { _ in
                [
                    LaunchdSimGuestProcess(pid: 10, executablePath: mercury),
                    LaunchdSimGuestProcess(pid: 11, executablePath: pride),
                ]
            },
            terminate: { process in terminated.withLock { $0.append(process.pid) }; return true }
        )

        #expect(reaper.reap(udid: "SIM") == ["com.apple.PridePoster"])
        #expect(terminated.withLock { $0 } == [11])
    }

    private struct World {
        let root: URL
        var data: URL { root.appendingPathComponent("data", isDirectory: true) }

        init() throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("trail-poster-reaper-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }

        /// An `.appex` with the Info.plist shape the runtime ships; returns its executable path.
        func appex(_ name: String, id: String, point: String) throws -> String {
            let bundle = root.appendingPathComponent("\(name).appex", isDirectory: true)
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            let info: [String: Any] = [
                "CFBundleIdentifier": id,
                "EXAppExtensionAttributes": ["EXExtensionPointIdentifier": point],
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            try data.write(to: bundle.appendingPathComponent("Info.plist"))
            return bundle.appendingPathComponent(name).path
        }

        /// PosterBoard's database with just the two tables the reaper reads.
        func posterDatabase(rows: [(uuid: String, provider: String, role: String)]) throws {
            let folder = data.appendingPathComponent(
                "Library/Application Support/PRBPosterExtensionDataStore/61",
                isDirectory: true
            )
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let path = folder.appendingPathComponent("PBFPosterExtensionDataStoreSQLiteDatabase.sqlite3").path
            var handle: OpaquePointer?
            try #require(sqlite3_open(path, &handle) == SQLITE_OK)
            defer { sqlite3_close(handle) }
            var sql = """
            CREATE TABLE poster (posterId INTEGER PRIMARY KEY, UUID TEXT, providerId TEXT);
            CREATE TABLE posterRoleMembership (posterUUID TEXT, roleId TEXT, roleSortKey INTEGER);
            """
            for row in rows {
                sql += "INSERT INTO poster (UUID, providerId) VALUES ('\(row.uuid)', '\(row.provider)');"
                sql += "INSERT INTO posterRoleMembership VALUES ('\(row.uuid)', '\(row.role)', 1);"
            }
            try #require(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
        }
    }
}
