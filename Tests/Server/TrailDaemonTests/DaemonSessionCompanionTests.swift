import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailDaemon

private final class FakeSessionGenerationCompanion: SessionGenerationCompanion, Sendable {
    enum Event: Sendable, Equatable {
        case started(id: Int)
        case ready(id: Int, sessionID: String, generation: UInt64)
        case ending(id: Int, sessionID: String, generation: UInt64)
        case stopped(id: Int)
    }

    let namespace: DeviceNamespace
    let events: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    private let runCounter = Mutex(0)

    init(namespace: DeviceNamespace) {
        self.namespace = namespace
        (events, continuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .unbounded)
    }

    var startedCount: Int {
        runCounter.withLock { $0 }
    }

    func runCompanion(generations: AsyncStream<SessionGenerationEvent>) async {
        let runID = runCounter.withLock { value in
            value += 1
            return value
        }
        continuation.yield(.started(id: runID))
        for await event in generations {
            switch event {
            case let .ready(access):
                continuation.yield(.ready(id: runID, sessionID: access.sessionID, generation: access.generation))
            case let .ending(sessionID, generation):
                continuation.yield(.ending(id: runID, sessionID: sessionID, generation: generation))
            }
        }
        continuation.yield(.stopped(id: runID))
    }
}

/// A host catalog signal as the daemon sees it: every `open()` gets its own stream, and a signal
/// reaches all of them. The daemon opens it more than once (the Runtime's power watch and the device
/// observation), so one shared stream would hand each signal to only one of them.
private final class FakeCatalogSignal: Sendable {
    private let continuations = Mutex<[AsyncStream<Void>.Continuation]>([])

    var changes: DaemonDeviceCatalogChanges {
        DaemonDeviceCatalogChanges { [self] in
            let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            continuations.withLock { $0.append(continuation) }
            return stream
        }
    }

    func yield() {
        for continuation in continuations.withLock({ $0 }) {
            continuation.yield()
        }
    }
}

@Suite("Daemon Session generation companions", .timeLimit(.minutes(1)))
struct DaemonSessionCompanionTests {
    @Test("Companion starts when matching namespace device becomes started and receives generation stream")
    func companionStartsAndReceivesGenerations() async throws {
        let deviceID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-0001")
        let started = try Self.makePhysicalDevice(deviceID: deviceID, monotonic: 2)
        let fixture = try Self.makeFixture(
            namespace: .iOSDevice,
            initialDevices: [],
            companionNamespace: .iOSDevice
        )
        var events = fixture.companion.events.makeAsyncIterator()

        await fixture.application.startDeviceFollow()
        #expect(fixture.companion.startedCount == 0)

        await fixture.adapter.setDevices([started])
        fixture.catalogSignal.yield()

        #expect(await events.next() == .started(id: 1))

        let hold = try await fixture.application.openSessionHold(
            connectionID: "companion-hold",
            deviceID: deviceID,
            owner: try Self.owner(index: 1, operation: "session.hold")
        )
        let sessionID = hold.snapshot.sessionID
        let generation = hold.snapshot.generation

        #expect(await events.next() == .ready(id: 1, sessionID: sessionID, generation: generation))

        await fixture.adapter.setDevices([])
        fixture.catalogSignal.yield()
        #expect(await events.next() == .stopped(id: 1))

        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Companion stops when device leaves started set and on daemon shutdown")
    func companionStopsWhenDeviceStopsAndOnShutdown() async throws {
        let deviceID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-0002")
        let started = try Self.makePhysicalDevice(deviceID: deviceID, monotonic: 1)
        let fixture = try Self.makeFixture(
            namespace: .iOSDevice,
            initialDevices: [started],
            companionNamespace: .iOSDevice
        )
        var events = fixture.companion.events.makeAsyncIterator()

        await fixture.application.startDeviceFollow()
        #expect(await events.next() == .started(id: 1))

        await fixture.adapter.setDevices([])
        fixture.catalogSignal.yield()
        #expect(await events.next() == .stopped(id: 1))

        await fixture.adapter.setDevices([started])
        fixture.catalogSignal.yield()
        #expect(await events.next() == .started(id: 2))

        let shutdownResult = await (await fixture.application.beginShutdown()).value
        #expect(shutdownResult.runtimeReport.cleanupFailures.isEmpty)
        #expect(await events.next() == .stopped(id: 2))
    }

    @Test("Device of another namespace does not start companion")
    func otherNamespaceDoesNotStartCompanion() async throws {
        let simulatorID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "sim-1")
        let simulator = try DeviceDescriptor(
            deviceID: simulatorID,
            platform: .iOS,
            environment: .simulator,
            name: "iPhone Simulator",
            runtime: "iOS",
            observedState: .started,
            bootIdentity: "boot-sim-1",
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: 1
        )
        let fixture = try Self.makeFixture(
            namespace: .iOSSimulator,
            initialDevices: [simulator],
            companionNamespace: .iOSDevice
        )

        await fixture.application.startDeviceFollow()
        _ = try await fixture.application.probeSession(
            deviceID: simulatorID,
            owner: try Self.owner(index: 1, operation: "session.probe")
        )

        let shutdownResult = await (await fixture.application.beginShutdown()).value
        #expect(shutdownResult.runtimeReport.cleanupFailures.isEmpty)
        #expect(fixture.companion.startedCount == 0)
    }

    private struct Fixture {
        let adapter: FakeSessionAdapter
        let companion: FakeSessionGenerationCompanion
        let application: DaemonApplication
        let catalogSignal: FakeCatalogSignal
    }

    private static func makeFixture(
        namespace: DeviceNamespace,
        initialDevices: [DeviceDescriptor],
        companionNamespace: DeviceNamespace
    ) throws -> Fixture {
        let adapter = FakeSessionAdapter(
            adapterID: "fake-\(namespace.rawValue)",
            namespace: namespace,
            devices: initialDevices
        )
        let catalogSignal = FakeCatalogSignal()
        let runtimeService = try DaemonRuntimeService(
            daemonBootID: "daemon-companion-tests",
            adapters: [adapter],
            clock: FakeRuntimeClock(),
            idGenerator: FakeIDGenerator(),
            deviceCatalogChanges: catalogSignal.changes
        )
        let companion = FakeSessionGenerationCompanion(namespace: companionNamespace)
        let application = DaemonApplication(
            runtimeService: runtimeService,
            sessionGenerationCompanions: [companion]
        )
        return Fixture(
            adapter: adapter,
            companion: companion,
            application: application,
            catalogSignal: catalogSignal
        )
    }

    private static func makePhysicalDevice(
        deviceID: DeviceID,
        monotonic: UInt64
    ) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .physical,
            name: "iPhone",
            runtime: "iOS 27.2",
            observedState: .started,
            bootIdentity: "boot-\(deviceID.nativeIdentifier)",
            sessionReadiness: .ready,
            physicalConnection: PhysicalDeviceConnection(
                transports: [.usb],
                activeTransport: .usb,
                hardwareModel: "iPhone18,1"
            ),
            observedMonotonicNanoseconds: monotonic
        )
    }

    private static func owner(index: Int, operation: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "companion-test-\(index)",
            operation: operation,
            correlationID: "companion-correlation-\(index)"
        )
    }
}
