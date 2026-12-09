import Foundation
import Testing
@testable import TrailDaemon
import TrailRuntime

@Suite("Device held by another Trail on the wire")
struct DaemonDeviceInUseWireTests {
    @Test("device_in_use names the holder's folder, process and build to the client")
    func holderCrossesTheWire() throws {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "4C6A71AA-C208-467E-88F1-306E0BF46F65")
        let holder = DeviceHolder(
            processID: 4242,
            dataHome: "/Users/someone/Library/Application Support/Trail",
            executable: "/Applications/Trail.app/Contents/MacOS/traild",
            buildIdentity: "build-1",
            sinceMilliseconds: 1_700_000_000_000
        )

        let mapped = DaemonWireMapper.wireError(
            holder.inUseError(deviceID: deviceID),
            correlationID: "corr-device-in-use",
        )

        let details = Dictionary(uniqueKeysWithValues: mapped.envelope.error.details.map { ($0.key, $0.value) })
        #expect(details["holderDataHome"] == "/Users/someone/Library/Application Support/Trail")
        #expect(details["holderProcessId"] == "4242")
        #expect(details["holderSince"] == "1700000000000")
        #expect(details["holderExecutable"] == "/Applications/Trail.app/Contents/MacOS/traild")
        #expect(details["holderBuild"] == "build-1")
    }
}
