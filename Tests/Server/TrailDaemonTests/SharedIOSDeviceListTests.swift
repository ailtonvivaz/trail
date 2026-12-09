import Foundation
import Testing
import TrailInstallation
import TrailRuntime

@testable import TrailDaemon

@Suite("Shared iPhone list", .timeLimit(.minutes(1)))
struct SharedIOSDeviceListTests {
    private func temporaryFile() throws -> (file: URL, cleanup: () -> Void) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-shared-ios-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (
            directory.appendingPathComponent("Trail-shared", isDirectory: true)
                .appendingPathComponent("ios-devices.json", isDirectory: false),
            { try? FileManager.default.removeItem(at: directory) }
        )
    }

    @Test("A UDID written by one process is read back by another, and the newest lastSeen wins")
    func roundTrip() async throws {
        let (file, cleanup) = try temporaryFile()
        defer { cleanup() }
        let first = SharedIOSDeviceList(fileURL: file)
        await first.record([.init(udid: "UDID-A", lastSeenMilliseconds: 100), .init(udid: "UDID-B", lastSeenMilliseconds: 50)])
        await first.record([.init(udid: "UDID-A", lastSeenMilliseconds: 40), .init(udid: "UDID-B", lastSeenMilliseconds: 90)])

        let second = SharedIOSDeviceList(fileURL: file)
        #expect(await second.entries() == [
            .init(udid: "UDID-A", lastSeenMilliseconds: 100),
            .init(udid: "UDID-B", lastSeenMilliseconds: 90),
        ])
        #expect(await second.udids() == ["UDID-A", "UDID-B"])
    }

    @Test("An iPhone not seen for longer than the maximum age leaves the list")
    func oldEntriesArePruned() async throws {
        let (file, cleanup) = try temporaryFile()
        defer { cleanup() }
        let list = SharedIOSDeviceList(fileURL: file)
        let maximumAge = SharedIOSDeviceList.maximumAge.components.seconds * 1000
        await list.record([.init(udid: "UDID-OLD", lastSeenMilliseconds: 1_000)])
        await list.record([.init(udid: "UDID-NEW", lastSeenMilliseconds: 1_000 + maximumAge + 1)])
        #expect(await list.udids() == ["UDID-NEW"])
    }

    @Test("A file Trail cannot read is empty and the next sighting rewrites it")
    func unreadableFileIsEmpty() async throws {
        let (file, cleanup) = try temporaryFile()
        defer { cleanup() }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file)
        let list = SharedIOSDeviceList(fileURL: file)
        #expect(await list.udids().isEmpty)
        await list.record([.init(udid: "UDID-A", lastSeenMilliseconds: 1)])
        #expect(await list.udids() == ["UDID-A"])
    }

    @Test("TRAIL_HOME turns the shared list off: no path, nothing read, nothing written")
    func isolatedDaemonHasNoList() async throws {
        let home = FileManager.default.temporaryDirectory
        #expect(TrailSharedIOSDeviceListFile.resolve(environment: ["TRAIL_HOME": "/tmp/trail-x"], homeDirectory: home) == nil)
        let list = SharedIOSDeviceList(fileURL: nil)
        await list.record([.init(udid: "UDID-A", lastSeenMilliseconds: 1)])
        #expect(await list.udids().isEmpty)
        #expect(await list.url == nil)
    }

    @Test("The known-device store copies each iPhone into the shared list, and only iPhones")
    func knownStoreFeedsSharedList() async throws {
        let (file, cleanup) = try temporaryFile()
        defer { cleanup() }
        let shared = SharedIOSDeviceList(fileURL: file)
        let store = SharedListRecordingKnownDeviceStore(base: InMemoryKnownDeviceStore(), shared: shared)
        try await store.save([
            KnownDevice(
                deviceID: try DeviceID(namespace: .iOSDevice, nativeIdentifier: "UDID-PHONE"),
                platform: .iOS, name: "Phone", runtime: "iOS 27", hardwareModel: "iPhone18,1",
                firstSeenMilliseconds: 1, lastSeenMilliseconds: 7, lastTransport: .network),
            KnownDevice(
                deviceID: try DeviceID(namespace: .androidDevice, nativeIdentifier: "serial-1"),
                platform: .android, name: "Pixel", runtime: "Android 16", hardwareModel: nil,
                firstSeenMilliseconds: 1, lastSeenMilliseconds: 9, lastTransport: .usb),
        ])
        #expect(await shared.entries() == [.init(udid: "UDID-PHONE", lastSeenMilliseconds: 7)])
        #expect(await store.load().count == 2)
    }
}
