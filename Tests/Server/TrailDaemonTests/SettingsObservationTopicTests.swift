import Foundation
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools
@testable import TrailDaemon

@Suite("Settings observation topics", .timeLimit(.minutes(1)))
struct SettingsObservationTopicTests {
    @Test("An Android device whose connection has no settings push keeps the daemon's own signal")
    func androidWithoutRunnerPushKeepsOwnSignal() async throws {
        let (application, deviceID) = try Self.makeApplication()
        // The fake connection has no `SystemSettingsChangeObserving`: the platform source fails
        // (logged, retried later) and the daemon's own change still reaches the topic.
        let settings = await application.observeAccessibilitySettingChanges(deviceID: deviceID)
        var settingsIterator = settings.makeAsyncIterator()
        let reader = await application.observeScreenReaderStateChanges(deviceID: deviceID)
        var readerIterator = reader.makeAsyncIterator()
        let owner = try SessionOwnerRequest(
            clientKind: .unknown,
            clientInstanceID: "settings-topic-test",
            operation: "tools.settings.test",
            correlationID: "settings-topic-test"
        )
        // The fake device has no tool providers, so both changes fail; each still signals (a
        // partial change moves the device) and the re-read drops an unchanged reading.
        _ = try? await application.screenReaderState(deviceID: deviceID, enabled: true, owner: owner)
        _ = try? await application.applyAccessibilitySetting(
            deviceID: deviceID,
            key: .textSize,
            value: "large",
            owner: owner
        )
        #expect(await settingsIterator.next() != nil)
        #expect(await readerIterator.next() != nil)
    }

    private static func makeApplication() throws -> (application: DaemonApplication, deviceID: DeviceID) {
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "emulator-5554")
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .android,
            environment: .emulator,
            name: "Settings Pixel",
            runtime: "Android Test",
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
