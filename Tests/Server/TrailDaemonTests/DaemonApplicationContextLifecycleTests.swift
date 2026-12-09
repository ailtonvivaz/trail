import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Daemon Application Context lifecycle")
struct DaemonApplicationContextLifecycleTests {
    @Test("Device stop closes the retained Application Context owner before Runtime teardown")
    func deviceStopClosesObservation() async throws {
        let fixture = try Fixture()
        let observation = try await fixture.application.openApplicationContextObservation(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("device-stop")
        )
        let owned = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(owned.owners.map(\.operation) == ["application.context.observe"])

        let result = try await fixture.application.stopDevice(deviceID: fixture.device.deviceID)

        #expect(!result.alreadyStopped)
        #expect(try await fixture.application.sessionSnapshots().isEmpty)
        #expect(await fixture.connection.shutdownCount == 1)
        await observation.close()
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Daemon shutdown closes retained Application Context observations")
    func daemonShutdownClosesObservation() async throws {
        let fixture = try Fixture()
        let observation = try await fixture.application.openApplicationContextObservation(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("daemon-shutdown")
        )

        let result = await (await fixture.application.beginShutdown()).value

        #expect(result.runtimeReport.cleanupFailures.isEmpty)
        #expect(await fixture.connection.shutdownCount == 1)
        await observation.close()
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "application-context-lifecycle-tests",
            operation: "application.context.observe",
            correlationID: "correlation-\(suffix)"
        )
    }

    private struct Fixture {
        let device: DeviceDescriptor
        let connection: ApplicationContextLifecycleConnection
        let application: DaemonApplication

        init() throws {
            let device = try DeviceDescriptor(
                deviceID: DeviceID(
                    namespace: .iOSSimulator,
                    nativeIdentifier: "application-context-lifecycle"
                ),
                platform: .iOS,
                environment: .simulator,
                name: "Application Context Device",
                runtime: "Test",
                observedState: .started,
                bootIdentity: "boot-application-context-lifecycle",
                sessionReadiness: .ready,
                observedMonotonicNanoseconds: 1
            )
            let initial = try ApplicationContextObservation(
                surface: .application("app.vivaz.target"),
                generation: 1,
                sequence: 1,
                observedAtMonotonicNanoseconds: 1
            )
            let connection = ApplicationContextLifecycleConnection(initial: initial)
            let runtime = try DaemonRuntimeService(
                daemonBootID: "daemon-application-context-lifecycle",
                adapters: [ApplicationContextLifecycleAdapter(
                    device: device,
                    connection: connection
                )]
            )
            self.device = device
            self.connection = connection
            self.application = DaemonApplication(runtimeService: runtime)
        }
    }
}

private actor ApplicationContextLifecycleConnection: ApplicationContextConnection {
    private let initial: ApplicationContextObservation
    private let stream: ApplicationContextObservationStream
    private let continuation: ApplicationContextObservationStream.Continuation
    private var shutdowns = 0

    init(initial: ApplicationContextObservation) {
        let pair = ApplicationContextObservationStream.makeStream()
        self.initial = initial
        self.stream = pair.stream
        self.continuation = pair.continuation
    }

    var shutdownCount: Int { shutdowns }

    func ping() async throws {}

    func shutdown() async -> SessionTeardownReport {
        shutdowns += 1
        continuation.finish()
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func observeApplicationContext() async throws -> ApplicationContextObservationStream {
        stream
    }

    func reconcileApplicationContext() async throws -> ApplicationContextObservation {
        initial
    }
}

private struct ApplicationContextLifecycleAdapter: SessionAdapter {
    let adapterID = "application-context-lifecycle-adapter"
    let namespace = DeviceNamespace.iOSSimulator
    let device: DeviceDescriptor
    let connection: ApplicationContextLifecycleConnection

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Unexpected lifecycle test device.")
        }
        return device
    }

    func stopDevice(_ deviceID: DeviceID) async throws -> DeviceStopResult {
        let current = try await resolveDevice(deviceID)
        let stopped = try DeviceDescriptor(
            deviceID: current.deviceID,
            platform: current.platform,
            environment: current.environment,
            name: current.name,
            runtime: current.runtime,
            observedState: .stopped,
            observedMonotonicNanoseconds: 2
        )
        return DeviceStopResult(device: stopped, alreadyStopped: false)
    }

    func createSession(
        for device: DeviceDescriptor,
        token: GenerationToken,
        policy: RuntimePolicy
    ) async throws -> any DeviceSessionConnection {
        _ = policy
        guard device.deviceID == self.device.deviceID, token.deviceID == device.deviceID else {
            throw TrailError(code: .deviceChanged, message: "Unexpected lifecycle generation.")
        }
        return connection
    }

    func recoverSessionAbsence(for deviceID: DeviceID) async -> SessionTeardownReport {
        _ = deviceID
        return SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}
