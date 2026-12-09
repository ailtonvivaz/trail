import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Daemon device list screen reader wire")
struct DaemonScreenReaderDeviceListWireTests {
    @Test("The list carries the reader of a device with a Session; other devices leave it out")
    func listsReader() throws {
        let withSession = try Self.device("with-session")
        let withoutSession = try Self.device("without-session")
        let snapshot = DeviceDiscoverySnapshot(devices: [withSession, withoutSession], diagnostics: [])
        let readers = [withSession.deviceID: ScreenReaderState(enabled: true, reader: .voiceOver)]

        let current = try DaemonWireMapper.deviceList(
            snapshot,
            screenReaders: readers,
            correlationID: "c",
            protocolVersion: .current
        )
        let byID = Dictionary(uniqueKeysWithValues: current.devices.map { ($0.deviceId, $0) })
        #expect(byID[withSession.deviceID.rawValue]?.screenReader == .init(enabled: true, reader: .voiceOver))
        #expect(byID[withoutSession.deviceID.rawValue]?.screenReader == nil)
    }

    private static func device(_ identifier: String) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: identifier),
            platform: .iOS,
            environment: .simulator,
            name: identifier,
            runtime: "iOS 27.2",
            observedState: .started,
            observedMonotonicNanoseconds: 1
        )
    }
}
