import Foundation
import Testing

@testable import TrailIOSDeviceTools

@Suite("Crash cursor store", .timeLimit(.minutes(1)))
struct IOSDeviceCrashCursorStoreTests {
    private static func folder() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-crash-cursor-\(UUID().uuidString)", isDirectory: true)
    }

    private static func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    @Test("A cursor is saved 0600 in a 0700 folder and read back")
    func roundTripUserOnly() throws {
        let directory = Self.folder()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileIOSDeviceCrashCursorStore(directory: directory)
        store.save("2026-11-26-100001", udid: "00008130-001C2B3C4D5E6F78")
        #expect(store.cursor(udid: "00008130-001C2B3C4D5E6F78") == "2026-11-26-100001")
        let file = directory.appendingPathComponent("00008130-001C2B3C4D5E6F78.crash-cursor")
        #expect(try Self.mode(file) == 0o600)
        #expect(try Self.mode(directory) == 0o700)
    }

    @Test("An identifier that could escape the folder is neither written nor read", arguments: [
        "../escape", "a/b", "/", "", "..",
    ])
    func unsafeIdentifier(udid: String) throws {
        let parent = Self.folder()
        let directory = parent.appendingPathComponent("cursors", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = FileIOSDeviceCrashCursorStore(directory: directory)
        store.save("2026-11-26-100001", udid: udid)
        #expect(store.cursor(udid: udid) == nil)
        let created = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        #expect(created.isEmpty || created == ["cursors"])
        let inside = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        #expect(inside.isEmpty)
    }
}
