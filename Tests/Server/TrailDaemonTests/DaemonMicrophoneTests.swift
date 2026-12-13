import Foundation
import Testing
import TrailAPITypes
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailDaemon

@Suite("Daemon microphone", .timeLimit(.minutes(1)))
struct DaemonMicrophoneTests {
    private struct Provider: MicrophoneProvider {
        let permission = "notDetermined"

        func supportedSources(for deviceID: DeviceID) -> [String] { ["silence", "speech"] }

        func set(
            _ selection: MicrophoneSelection,
            using access: DeviceSessionAccess,
            onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
        ) async throws {}

        func stop(deviceID: DeviceID) async {}
    }

    private let deviceID: DeviceID
    private let runtime: DaemonRuntimeService
    private let application: DaemonApplication
    private let owner: SessionOwnerRequest
    private let selection = MicrophoneSelection(source: "speech", applicationID: "com.example.app", text: "Hello")

    init() throws {
        let id = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "SIMULATOR")
        deviceID = id
        let device = try DeviceDescriptor(
            deviceID: id, platform: .iOS, environment: .simulator,
            name: "Simulator", runtime: "iOS", observedState: .started, bootIdentity: "boot",
            observedMonotonicNanoseconds: 1
        )
        let clock = FakeRuntimeClock(now: 1_000)
        let service = try DaemonRuntimeService(
            daemonBootID: "boot", adapters: [FakeSessionAdapter(devices: [device])],
            clock: clock, idGenerator: FakeIDGenerator()
        )
        runtime = service
        application = DaemonApplication(
            runtimeService: service, screenStreamClock: clock, microphoneProvider: Provider()
        )
        owner = try SessionOwnerRequest(clientKind: .cli, clientInstanceID: "one", operation: "set", correlationID: "c1")
    }

    private actor NativeProvider: MicrophoneProvider {
        nonisolated let permission = "managedBySimulator"
        nonisolated func supportedSources(for deviceID: DeviceID) -> [String] { ["host"] }
        private var callback: (@Sendable (MicrophoneProviderEvent) -> Void)?
        func set(
            _ selection: MicrophoneSelection,
            using access: DeviceSessionAccess,
            onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
        ) async throws { callback = onEvent }
        func stop(deviceID: DeviceID) async throws { callback = nil }
        func changeInput() { callback?(.failed) }
    }

    @Test("An external input change releases the daemon lease without asking for Trail access")
    func nativeRelease() async throws {
        let provider = NativeProvider()
        let native = DaemonApplication(runtimeService: runtime, microphoneProvider: provider)
        let report = try await native.hostReadiness()
        #expect(!report.probes.flatMap(\.hostChecks).contains { $0.code == "host_microphone" })
        _ = try await native.setMicrophone(
            deviceID: deviceID, selection: .init(source: "host", applicationID: "com.example.app"), owner: owner
        )
        #expect(try await native.sessionSnapshots().flatMap(\.owners).map(\.clientKind) == [.daemon])
        var events = runtime.leaseChanges.changes().makeAsyncIterator()
        await provider.changeInput()
        _ = try #require(await events.next())
        #expect(try await native.sessionSnapshots().flatMap(\.owners) == [])
        #expect(await native.microphoneController.state(deviceID: deviceID).source == "off")
        _ = await native.beginShutdown().value
    }

    @Test("The provider keeps only a daemon lease until the simulator stops")
    func leaseLifetime() async throws {
        _ = try await application.setMicrophone(deviceID: deviceID, selection: selection, owner: owner)
        let leases = try await application.sessionSnapshots().flatMap(\.owners)
        #expect(leases.map(\.clientKind) == [.daemon])
        _ = try await application.stopDevice(deviceID: deviceID)
        let reset = await application.microphoneController.state(deviceID: deviceID)
        #expect(reset.source == "off")
        #expect(reset.applicationID == nil)
        #expect(try await application.sessionSnapshots().flatMap(\.owners) == [])
        _ = await application.beginShutdown().value
    }

    @Test("Disabling microphone simulation releases the retained lease")
    func disableSimulation() async throws {
        _ = try await application.setMicrophone(deviceID: deviceID, selection: selection, owner: owner)
        let state = try await application.setMicrophone(
            deviceID: deviceID, selection: .init(source: "off"), owner: owner
        )
        #expect(state.source == "off")
        #expect(state.applicationID == nil)
        #expect(try await application.sessionSnapshots().flatMap(\.owners) == [])
        _ = await application.beginShutdown().value
    }

    @Test("The topic replays the current source and pushes the same state as a selection")
    func observation() async throws {
        let registry = ObservationTopicRegistry.standard(application: application)
        let topic = try #require(registry.descriptor(named: "microphone"))
        let feed = try await topic.makeFeed(
            ObservationKey(topic: "microphone", deviceID: deviceID),
            ObservationClientIdentity(kind: "test", instanceID: "observer")
        )
        let (bodies, continuation) = AsyncStream<Data>.makeStream()
        let running = Task {
            defer { continuation.finish() }
            try await feed.run { body in continuation.yield(body) }
        }
        defer { running.cancel() }
        var iterator = bodies.makeAsyncIterator()
        let snapshot = try #require(await iterator.next())
        let decoder = JSONDecoder()
        let initial = try decoder.decode(Components.Schemas.MicrophoneState.self, from: snapshot)
        #expect(initial.source == "off")
        #expect(try await application.sessionSnapshots() == [])
        let state = try await application.setMicrophone(deviceID: deviceID, selection: selection, owner: owner)
        let change = try #require(await iterator.next())
        let pushed = try decoder.decode(Components.Schemas.MicrophoneState.self, from: change)
        #expect(pushed == DaemonWireMapper.microphone(state))
        _ = await application.beginShutdown().value
    }

    @Test("Changing a source still checks the second agent's control reservation")
    func agentControl() async throws {
        let previous = try await application.setMicrophone(deviceID: deviceID, selection: selection, owner: owner)
        let other = try SessionOwnerRequest(clientKind: .mcp, clientInstanceID: "two", operation: "set", correlationID: "c2")
        let error = await #expect(throws: TrailError.self) {
            try await application.setMicrophone(deviceID: deviceID, selection: .init(source: "silence"), owner: other)
        }
        #expect(error?.code == .deviceControlConflict)
        #expect(await application.microphoneController.state(deviceID: deviceID) == previous)
        _ = await application.beginShutdown().value
    }

    @Test("A rejected first selection releases both leases")
    func failedSelection() async throws {
        let error = await #expect(throws: TrailError.self) {
            try await application.setMicrophone(deviceID: deviceID, selection: .init(source: "speech"), owner: owner)
        }
        #expect(error?.code == .invalidArgument)
        #expect(try await application.sessionSnapshots().flatMap(\.owners) == [])
        _ = await application.beginShutdown().value
    }

    @Test("A physical device reports unsupported without acquiring a session", arguments: [
        DeviceNamespace.iOSDevice, .androidDevice,
    ])
    func physicalDevice(namespace: DeviceNamespace) async throws {
        let physical = try DeviceID(namespace: namespace, nativeIdentifier: "TESTSERIAL01")
        let state = try await application.microphone(deviceID: physical, owner: owner)
        #expect(state.source == "unsupported")
        #expect(state.unsupportedReason == "physicalDevice")
        #expect(try await application.sessionSnapshots() == [])
        _ = await application.beginShutdown().value
    }

    @Test("Doctor flags missing permission while the simulator stays ready")
    func readiness() async throws {
        let report = try await application.hostReadiness()
        #expect(report.canUseTrail)
        let checks = report.probes.flatMap(\.hostChecks)
        #expect(checks.map(\.code) == ["host_microphone"])
        #expect(checks.map(\.status) == [.attention])
        _ = await application.beginShutdown().value
    }

    private actor FakeDriver: DaemonMicrophoneDriverControlling {
        private(set) var current: DaemonMicrophoneDriverStatus = .missing
        private(set) var calls: [String] = []

        func status() -> DaemonMicrophoneDriverStatus { current }

        func install() throws -> DaemonMicrophoneDriverStatus {
            calls.append("install")
            current = .installed
            return current
        }

        func remove() throws -> DaemonMicrophoneDriverStatus {
            calls.append("remove")
            current = .missing
            return current
        }
    }

    @Test("The driver is read without a device session and changed on request")
    func driver() async throws {
        let fake = FakeDriver()
        let app = DaemonApplication(runtimeService: runtime, microphoneDriver: fake)
        #expect(try await app.microphoneDriverStatus() == .missing)
        #expect(try await app.changeMicrophoneDriver(.install) == .installed)
        #expect(try await app.microphoneDriverStatus() == .installed)
        #expect(try await app.changeMicrophoneDriver(.remove) == .missing)
        #expect(await fake.calls == ["install", "remove"])
        #expect(try await app.sessionSnapshots().isEmpty)
        #expect(DaemonWireMapper.microphoneDriver(.notLoaded).status == .notLoaded)
        _ = await app.beginShutdown().value
    }

    @Test("A host without the driver reports the capability as unavailable")
    func driverUnavailable() async throws {
        await #expect(throws: TrailError.self) { try await application.microphoneDriverStatus() }
        await #expect(throws: TrailError.self) { try await application.changeMicrophoneDriver(.install) }
        _ = await application.beginShutdown().value
    }

    @Test("Only a recording on the same device receives the event, on its video clock")
    func timeline() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let timeline = try ScreenVideoTimeline(url: url, startedAtMonotonicNanoseconds: 50)
        let timelines = DaemonMicrophoneTimelines()
        let other = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "OTHER")
        let event = MicrophoneEvent(source: "file", kind: "finished", timestamp: 42, duration: 1, fileName: "test.wav")
        timelines.replace(with: [deviceID: timeline])
        timelines.append(event, deviceID: other, at: 60)
        timelines.append(event, deviceID: deviceID, at: 70)
        timelines.replace(with: [:])
        timelines.append(event, deviceID: deviceID, at: 80)
        timeline.close()
        let received = try JSONDecoder().decode(ScreenVideoEvent.self, from: Data(contentsOf: url))
        #expect(received == ScreenVideoEvent(t: 20, kind: .microphone, microphone: event))
    }
}
