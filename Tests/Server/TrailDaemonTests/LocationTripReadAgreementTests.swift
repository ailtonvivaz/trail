import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailDaemon

@Suite("Location trip read agrees with the topic source", .timeLimit(.minutes(1)))
struct LocationTripReadAgreementTests {
    @Test("A start that failed leaves no controller, yet the read reports the published failed status")
    func failedStartIsReadAsFailed() async throws {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Trip iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: UUID().uuidString,
            observedMonotonicNanoseconds: 1
        )
        let clock = FakeRuntimeClock(now: 1_000)
        let service = try DaemonRuntimeService(
            daemonBootID: UUID().uuidString,
            adapters: [FakeSessionAdapter(devices: [device])],
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        let application = DaemonApplication(runtimeService: service, screenStreamClock: clock)

        let idle = try await application.locationTrip(deviceID: deviceID)
        #expect(idle.phase == .idle)

        let failed = LocationTripStatus(phase: .failed, failureDescription: "start failed")
        application.locationTripStates.publish(failed, for: deviceID)

        let read = try await application.locationTrip(deviceID: deviceID)
        #expect(read == failed)
        #expect(application.locationTripStates.latest(for: deviceID) == read)
    }
}
