import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

struct RuntimeConformanceTests {
    @Test("The fake passes the adapter-neutral shared lifecycle")
    func fakeLifecycle() async throws {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "conformance")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "iPhone",
            runtime: "iOS",
            observedState: .started,
            bootIdentity: "boot-conformance",
            observedMonotonicNanoseconds: 1
        )
        let adapter = FakeSessionAdapter(devices: [device])
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon",
            adapters: [adapter],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )

        let result = try await RuntimeConformanceHarness.exerciseSharedLifecycle(
            runtime: runtime,
            deviceID: deviceID
        )
        #expect(result.firstSessionID == result.secondSessionID)
        #expect(result.generation == 1)
        #expect(result.finalSnapshots.first?.refcount == 0)
        let createCount = await adapter.createCount()
        #expect(createCount == 1)
        _ = await runtime.shutdown()
    }
}
