import Foundation
import Testing
@testable import TrailIOSDevice

@Suite("Orphan marker of the iPhone media sessions (I1-d)")
struct IOSDeviceMediaMarkerTests {
    private static func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("trail-media-marker-\(UUID().uuidString)")
    }

    @Test("In memory, a marker keeps what was added until it is struck")
    func inMemory() {
        let marker = IOSDeviceMediaMarker(directory: nil, udid: "udid")
        let first = UUID()
        let second = UUID()
        marker.add(first)
        marker.add(second)
        marker.add(first)
        #expect(marker.ids() == [first.uuidString.lowercased(), second.uuidString.lowercased()])
        marker.remove(first)
        #expect(marker.ids() == [second.uuidString.lowercased()])
        marker.remove(second)
        #expect(marker.ids().isEmpty)
    }

    @Test("On disk, a marker survives the daemon: another instance sees the same sessions, per device")
    func onDisk() throws {
        let directory = Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let marker = IOSDeviceMediaMarker(directory: directory, udid: "00008130-AAAA")
        marker.add(id)

        let reborn = IOSDeviceMediaMarker(directory: directory, udid: "00008130-AAAA")
        #expect(reborn.ids() == [id.uuidString.lowercased()])
        #expect(IOSDeviceMediaMarker(directory: directory, udid: "00008130-BBBB").ids().isEmpty)

        reborn.remove(id)
        #expect(IOSDeviceMediaMarker(directory: directory, udid: "00008130-AAAA").ids().isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(files.isEmpty, "a struck marker leaves no file behind")
    }

    @Test("A UDID cannot shape a path outside the directory")
    func udidCannotEscape() throws {
        let directory = Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = IOSDeviceMediaMarker(directory: directory, udid: "../../etc/passwd")
        marker.add(UUID())
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(files.count == 1)
        #expect(files.first?.contains("/") == false)
    }
}
