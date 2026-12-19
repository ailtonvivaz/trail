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
        /// UDIDs of the simulators that booted before Core Audio last restarted.
        nonisolated let silenced: Set<String>

        let duringInstall: @Sendable () async -> Void

        init(silenced: Set<String> = [], duringInstall: @escaping @Sendable () async -> Void = {}) {
            self.silenced = silenced
            self.duringInstall = duringInstall
        }

        nonisolated func simulatorsWithoutSound(udids: Set<String>) -> Set<String> {
            silenced.intersection(udids)
        }

        func status() -> DaemonMicrophoneDriverStatus { current }

        func install() async throws -> DaemonMicrophoneDriverStatus {
            await duringInstall()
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
        #expect(try await app.microphoneDriverStatus().status == .missing)
        #expect(try await app.changeMicrophoneDriver(.install).status == .installed)
        #expect(try await app.microphoneDriverStatus().status == .installed)
        #expect(try await app.changeMicrophoneDriver(.remove).status == .missing)
        #expect(await fake.calls == ["install", "remove"])
        #expect(try await app.sessionSnapshots().isEmpty)
        let report = DaemonMicrophoneDriverReport(status: .notLoaded, openSimulators: [], simulatorsWithoutSound: [])
        #expect(DaemonWireMapper.microphoneDriver(report).status == .notLoaded)
        _ = await app.beginShutdown().value
    }

    @Test("Reading the simulator microphone driver does not wait for Android discovery")
    func driverDiscoversOnlySimulators() async throws {
        let android = FakeSessionAdapter(adapterID: "fake-android", namespace: .androidEmulator)
        let ios = FakeSessionAdapter()
        let service = try DaemonRuntimeService(daemonBootID: "boot", adapters: [android, ios])
        let app = DaemonApplication(runtimeService: service, microphoneDriver: FakeDriver())

        _ = try await app.microphoneDriverStatus()
        #expect(await ios.recordedEvents().map(\.stage) == [.discovery])
        #expect(await android.recordedEvents().isEmpty)
        _ = await app.beginShutdown().value
    }

    @Test("A simulator that opens while the driver prompt is up is reported but never restarted",
          arguments: [true, false])
    func newSimulatorDuringAuthorization(explicitConfirmation: Bool) async throws {
        let first = try DeviceDescriptor(
            deviceID: deviceID, platform: .iOS, environment: .simulator, name: "iPhone", runtime: "iOS",
            observedState: .started, bootIdentity: "first", observedMonotonicNanoseconds: 1
        )
        let other = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "OTHER"), platform: .iOS,
            environment: .simulator, name: first.name, runtime: "iOS",
            observedState: .started, bootIdentity: "other", observedMonotonicNanoseconds: 1
        )
        let adapter = FakeSessionAdapter(devices: [first])
        let service = try DaemonRuntimeService(
            daemonBootID: "boot", adapters: [adapter], clock: FakeRuntimeClock(now: 1_000), idGenerator: FakeIDGenerator()
        )
        let driver = FakeDriver(silenced: [other.deviceID.nativeIdentifier]) {
            await adapter.setDevices([first, other])
        }
        let app = DaemonApplication(runtimeService: service, microphoneDriver: driver)
        let report = try await app.changeMicrophoneDriver(
            .install, restartSimulators: true,
            confirmedSimulatorIDs: explicitConfirmation ? [first.deviceID.rawValue] : nil
        )
        #expect(report.simulatorsWithoutSound.map(\.deviceID) == [other.deviceID])
        #expect(await adapter.recordedEvents().allSatisfy { $0.stage != .start && $0.stage != .stop })
        _ = await app.beginShutdown().value
    }

    @Test("A stale confirmation stops before asking for a password or interrupting audio")
    func staleDriverConfirmation() async throws {
        let driver = FakeDriver()
        let app = DaemonApplication(runtimeService: runtime, microphoneDriver: driver)
        for restart in [true, false] {
            do {
                _ = try await app.changeMicrophoneDriver(.install, restartSimulators: restart, confirmedSimulatorIDs: [])
                Issue.record("Unexpected driver change")
            } catch let error as TrailError {
                #expect(error.code == .confirmationRequired)
            }
        }
        #expect(await driver.calls.isEmpty)
        _ = await app.beginShutdown().value
    }

    @Test("A simulator another Trail holds blocks the driver change before authorization")
    func occupiedSimulator() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func registry(_ pid: Int32) -> FileDeviceOwnershipRegistry {
            FileDeviceOwnershipRegistry(
                directory: directory, dataHome: directory.appendingPathComponent(String(pid)),
                executable: directory.appendingPathComponent("traild"), buildIdentity: "uuid:test",
                processID: pid, processIsAlive: { _ in true }
            )
        }
        let other = registry(101)
        let held = try other.acquire(deviceID)
        defer { held.release() }
        let adapter = FakeSessionAdapter(devices: await runtime.openSimulators())
        let service = try DaemonRuntimeService(
            daemonBootID: "boot", adapters: [adapter], clock: FakeRuntimeClock(now: 1_000),
            idGenerator: FakeIDGenerator(), ownership: registry(202)
        )
        let driver = FakeDriver()
        let app = DaemonApplication(runtimeService: service, microphoneDriver: driver)
        do {
            _ = try await app.changeMicrophoneDriver(.install, restartSimulators: true)
            Issue.record("Unexpected driver change")
        } catch let error as TrailError {
            #expect(error.code == .deviceInUse)
        }
        #expect(await driver.calls.isEmpty)
        _ = await app.beginShutdown().value
    }

    @Test("The driver lists the open simulators and restarts only those without sound, when asked")
    func driverRestartsSimulatorsWithoutSound() async throws {
        func simulator(_ udid: String, _ name: String, _ state: DeviceObservedState) throws -> DeviceDescriptor {
            try DeviceDescriptor(
                deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: udid), platform: .iOS,
                environment: .simulator, name: name, runtime: "iOS", observedState: state,
                bootIdentity: state == .started ? "boot-\(udid)" : nil, observedMonotonicNanoseconds: 1
            )
        }
        let silent = try simulator("SILENT", "iPhone A", .started)
        let fine = try simulator("FINE", "iPhone B", .started)
        let off = try simulator("OFF", "iPhone C", .stopped)
        let adapter = FakeSessionAdapter(devices: [silent, fine, off])
        let service = try DaemonRuntimeService(
            daemonBootID: "boot", adapters: [adapter], clock: FakeRuntimeClock(now: 1_000), idGenerator: FakeIDGenerator()
        )
        let app = DaemonApplication(runtimeService: service, microphoneDriver: FakeDriver(silenced: ["SILENT"]))
        let named = { (device: DeviceDescriptor) in DaemonMicrophoneDriverSimulator(deviceID: device.deviceID, name: device.name) }

        let before = try await app.microphoneDriverStatus()
        #expect(Set(before.openSimulators.map(\.name)) == ["iPhone A", "iPhone B"])
        #expect(before.simulatorsWithoutSound == [named(silent)])

        _ = try await app.changeMicrophoneDriver(.install)
        let lifecycle = { await adapter.recordedEvents().filter { $0.stage == .start || $0.stage == .stop } }
        #expect(try await lifecycle().isEmpty)

        let after = try await app.changeMicrophoneDriver(.install, restartSimulators: true)
        #expect(after.status == .installed)
        #expect(try await lifecycle().map(\.deviceID) == [silent.deviceID, silent.deviceID])
        let wire = DaemonWireMapper.microphoneDriver(after)
        #expect(wire.openSimulators.count == 2)
        #expect(wire.simulatorsWithoutSound.map(\.deviceId) == [silent.deviceID.rawValue])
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
