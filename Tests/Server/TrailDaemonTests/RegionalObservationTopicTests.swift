import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailDaemon

@Suite("Regional observation topic", .timeLimit(.minutes(1)))
struct RegionalObservationTopicTests {
    @Test("The topic is a device state topic")
    func registered() throws {
        let (application, _) = try Self.makeApplication()
        let registry = ObservationTopicRegistry.standard(application: application)
        let descriptor = try #require(registry.descriptor(named: "regional"))
        #expect(descriptor.topicClass == .state)
        #expect(descriptor.scope == .device)
    }

    @Test("An apply through the daemon signals that device")
    func applySignals() async throws {
        let (application, deviceID) = try Self.makeApplication()
        let own = application.regionalChanges(deviceID: deviceID)
        let owner = try SessionOwnerRequest(
            clientKind: .unknown,
            clientInstanceID: "regional-topic-test",
            operation: "tools.regional.set",
            correlationID: "regional-topic-test"
        )
        // The fake device has no regional provider, so the apply fails: the signal still fires
        // (a partial apply moves the device) and the re-read drops an unchanged reading.
        _ = try? await application.applyRegionalChanges(
            RegionalChanges(languages: ["en-US"]),
            relaunchArguments: [],
            deviceID: deviceID,
            owner: owner
        )
        var ownIterator = own.makeAsyncIterator()
        #expect(await ownIterator.next() != nil)
    }

    @Test("The topic signal merges the daemon's changes and survives a device with no platform signal")
    func mergedSignalKeepsOwnChanges() async throws {
        let (application, deviceID) = try Self.makeApplication()
        let owner = try SessionOwnerRequest(
            clientKind: .unknown,
            clientInstanceID: "regional-topic-test",
            operation: "tools.regional.set",
            correlationID: "regional-topic-test"
        )
        let observer = try SessionOwnerRequest(
            clientKind: .unknown,
            clientInstanceID: "regional-topic-observer",
            operation: "regional.observe-changes",
            correlationID: "regional-topic-observer"
        )
        // The fake connection has no regional signal: the platform source fails and is left out
        // (logged), the daemon's own signal still reaches the topic.
        let merged = application.observeRegionalChanges(deviceID: deviceID, owner: observer)
        _ = try? await application.applyRegionalChanges(
            RegionalChanges(languages: ["en-US"]),
            relaunchArguments: [],
            deviceID: deviceID,
            owner: owner
        )
        var iterator = merged.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }

    /// The fake phone has no regional provider, so each reading is a failure; its code tells how far it got.
    @Test("On a phone nobody uses the topic opens nothing, and reads again once a command opened it")
    func idlePhoneIsNotOpened() async throws {
        let deviceID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-001A2B3C4D5E6F70")
        let adapter = FakeSessionAdapter(adapterID: "fake-ios-device", namespace: .iOSDevice, devices: [
            try DeviceDescriptor(
                deviceID: deviceID,
                platform: .iOS,
                environment: .physical,
                name: "Regional phone",
                runtime: "iOS Test",
                observedState: .started,
                bootIdentity: UUID().uuidString,
                physicalConnection: PhysicalDeviceConnection(
                    transports: [.usb],
                    activeTransport: .usb,
                    hardwareModel: "iPhone18,1"
                ),
                observedMonotonicNanoseconds: 1
            ),
        ])
        let clock = FakeRuntimeClock(now: 1_000)
        let service = try DaemonRuntimeService(
            daemonBootID: UUID().uuidString,
            adapters: [adapter],
            clock: clock,
            idGenerator: FakeIDGenerator(),
            ownership: QuietOwnershipRegistry()
        )
        var recoveries = service.deviceReadingRecoveries().makeAsyncIterator()
        let application = DaemonApplication(runtimeService: service, screenStreamClock: clock)
        let descriptor = try #require(ObservationTopicRegistry.standard(application: application).descriptor(named: "regional"))
        let feed = try await descriptor.makeFeed(
            ObservationKey(topic: "regional", deviceID: deviceID),
            ObservationClientIdentity(kind: "test", instanceID: "regional-topic-test")
        )
        let (readings, continuation) = AsyncStream<String>.makeStream()
        let running = Task { try await feed.run { continuation.yield(String(decoding: $0, as: UTF8.self)) } }
        defer { running.cancel() }
        var iterator = readings.makeAsyncIterator()

        #expect(try #require(await iterator.next()).contains("not_in_use"))
        #expect(await adapter.createCount() == 0)

        let command = try await service.openSession(deviceID: deviceID, owner: try SessionOwnerRequest(
            clientKind: .cli,
            clientInstanceID: "regional-topic-test",
            operation: "device.tap",
            correlationID: "regional-topic-test"
        ))
        #expect(await recoveries.next() != nil)
        #expect(try #require(await iterator.next()).contains("not_in_use") == false)
        #expect(await adapter.createCount() == 1)
        await command.handle.close()
    }

    private static func makeApplication() throws -> (application: DaemonApplication, deviceID: DeviceID) {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "Regional iPhone",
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
        return (DaemonApplication(runtimeService: service, screenStreamClock: clock), deviceID)
    }
}

/// Never says that a holder changed. Taking a phone is signaled when its Session starts to open, too early to read
/// through it: only the opened Session is left to wake a reading.
private struct QuietOwnershipRegistry: DeviceOwnershipRegistry {
    private let base = UnsharedDeviceOwnershipRegistry()

    func acquire(_ deviceID: DeviceID) throws -> any DeviceOwnership { try base.acquire(deviceID) }
    func ownedDevices() -> AsyncStream<Set<DeviceID>> { base.ownedDevices() }
    func foreignHolder(of deviceID: DeviceID) -> DeviceHolder? { base.foreignHolder(of: deviceID) }
    func holderChanges() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    func requestRelease(_ deviceID: DeviceID, timeoutNanoseconds: UInt64) async throws -> DeviceHolder? {
        try await base.requestRelease(deviceID, timeoutNanoseconds: timeoutNanoseconds)
    }
    func watchReleaseRequests(_ release: @escaping @Sendable (DeviceID, DeviceHolder) async -> Void) {
        base.watchReleaseRequests(release)
    }
    func reportReleasePhase(_ deviceID: DeviceID, _ phase: DeviceReleasePhase) {
        base.reportReleasePhase(deviceID, phase)
    }
    func stopWatching() { base.stopWatching() }
}
