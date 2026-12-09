import Foundation
import Testing
import TrailRuntime

@testable import TrailDaemon

@Suite("Known device store permissions", .timeLimit(.minutes(1)))
struct FileKnownDeviceStorePermissionsTests {
    @Test("The known-devices file is 0600 inside a 0700 directory")
    func savedUserOnly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-known-perms-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileKnownDeviceStore(dataDirectory: directory)
        try await store.save([
            KnownDevice(
                deviceID: try DeviceID(namespace: .iOSDevice, nativeIdentifier: "abc"),
                platform: .iOS, name: "Phone", runtime: "iOS 27", hardwareModel: "iPhone18,1",
                firstSeenMilliseconds: 1, lastSeenMilliseconds: 2, lastTransport: .usb)
        ])
        let file = await store.url
        func mode(_ url: URL) throws -> Int {
            (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
        }
        #expect(try mode(file) == 0o600)
        #expect(try mode(file.deletingLastPathComponent()) == 0o700)
    }
}
