import Foundation
import Testing
@testable import TrailDaemon
import TrailRuntime
import TrailTools

@Suite("Daemon Network traffic change signal", .timeLimit(.minutes(1)))
struct DaemonNetworkTrafficChangesTests {
    @Test("starting and stopping the traffic each signal the device's observers")
    func startAndStopSignal() async throws {
        let fixture = try DaemonNetworkTrafficControllerTests.makeFixture(suffix: "changes")
        defer { DaemonNetworkTrafficControllerTests.removeFixtureDirectory(fixture.dataDirectory) }
        let deviceID = fixture.device.deviceID
        var changes = fixture.controller.changes(for: deviceID).makeAsyncIterator()

        _ = try await fixture.controller.start(
            deviceID: deviceID,
            request: NetworkTrafficStartRequest(applicationID: "com.example.network", trafficID: "traffic-changes"),
            owner: try DaemonNetworkTrafficControllerTests.owner(suffix: "changes")
        )
        #expect(await changes.next() != nil)

        _ = await fixture.controller.stop(deviceID: deviceID)
        #expect(await changes.next() != nil)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("another device's traffic does not signal this device")
    func otherDeviceIsQuiet() async throws {
        let fixture = try DaemonNetworkTrafficControllerTests.makeFixture(suffix: "quiet")
        defer { DaemonNetworkTrafficControllerTests.removeFixtureDirectory(fixture.dataDirectory) }
        let other = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "traffic-other")
        let stream = fixture.controller.changes(for: other)
        let heard = Task { () -> Bool in
            for await _ in stream { return true }
            return false
        }

        _ = try await fixture.controller.start(
            deviceID: fixture.device.deviceID,
            request: NetworkTrafficStartRequest(applicationID: "com.example.network", trafficID: "traffic-quiet"),
            owner: try DaemonNetworkTrafficControllerTests.owner(suffix: "quiet")
        )
        _ = await fixture.controller.stop(deviceID: fixture.device.deviceID)
        heard.cancel()
        #expect(await heard.value == false)
        _ = await fixture.runtimeService.shutdown()
    }

    @Test("the open connection count alone is not a change; a lifecycle or inspector change is")
    func materialChange() throws {
        let device = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "material")
        func state(
            count: Int = 0,
            lifecycle: NetworkTrafficLifecycle = .intercepting,
            inspector: NetworkTrafficInspector? = nil
        ) -> NetworkTrafficState {
            NetworkTrafficState(
                deviceID: device,
                lifecycle: lifecycle,
                trafficID: "t",
                applicationID: "com.example.app",
                openConnectionCount: count,
                inspector: inspector
            )
        }
        let base = state()
        #expect(!DaemonNetworkTrafficController.materiallyDiffers(base, state(count: 7)))
        #expect(DaemonNetworkTrafficController.materiallyDiffers(base, state(lifecycle: .reattachRequired)))
        #expect(DaemonNetworkTrafficController.materiallyDiffers(
            base,
            state(inspector: NetworkTrafficInspector(endpoint: "127.0.0.1:8081", targetID: "1-2"))
        ))
        #expect(DaemonNetworkTrafficController.materiallyDiffers(nil, base))
        #expect(DaemonNetworkTrafficController.materiallyDiffers(base, nil))
        #expect(!DaemonNetworkTrafficController.materiallyDiffers(nil, nil))
    }
}
