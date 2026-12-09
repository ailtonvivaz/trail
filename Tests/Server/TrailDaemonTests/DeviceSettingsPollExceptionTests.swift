import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("ios_device_settings poll exception", .timeLimit(.minutes(1)))
struct DeviceSettingsPollExceptionTests {
    @Test("The exception names the settings topic only (VoiceOver is pushed), 10 s, iOS, and is in the doctor's list")
    func declared() {
        let entry = ObservationPollExceptions.iOSDeviceSettings
        #expect("\(entry.code)" == "ios_device_settings")
        #expect(entry.topics == ["accessibilitySettings"])
        #expect(entry.interval == .seconds(10))
        #expect(entry.report.intervalMilliseconds == 10_000)
        let codes = ObservationPollExceptions.all.map { "\($0.code)" }
        #expect(codes.contains("ios_device_settings"))
        // Process discovery is not a poll exception.
        #expect(!codes.contains("ios_device_process_discovery"))
    }

    @Test("Without an observer nothing is read or opened")
    func noObserverNoRead() async throws {
        let counters = Counters()
        let deviceID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008110-001234567890801E")
        _ = try await Self.feed(deviceID: deviceID, counters: counters, signals: AsyncStream<Void>.makeStream().0)
        try await Task.sleep(for: .milliseconds(200))
        #expect(counters.reads.withLock { $0 } == 0)
        #expect(counters.opened.withLock { $0 } == 0)
    }

    @Test("A change signal re-reads a physical iPhone at once, not after 10 s")
    func signalRereads() async throws {
        let counters = Counters()
        let deviceID = try DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008110-001234567890801E")
        let (signals, signal) = AsyncStream<Void>.makeStream()
        let feed = try await Self.feed(deviceID: deviceID, counters: counters, signals: signals)
        let task = Task { try await feed.run { _ in } }
        defer { task.cancel() }
        try await eventually { counters.reads.withLock { $0 } == 1 }
        signal.yield()
        try await eventually { counters.reads.withLock { $0 } == 2 }
    }

    @Test("A simulator keeps its own cadence: no extra timer read")
    func simulatorUnchanged() async throws {
        let counters = Counters()
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
        let feed = try await Self.feed(deviceID: deviceID, counters: counters, signals: AsyncStream<Void>.makeStream().0)
        let task = Task { try await feed.run { _ in } }
        defer { task.cancel() }
        try await eventually { counters.reads.withLock { $0 } == 1 }
        try await Task.sleep(for: .milliseconds(400))
        #expect(counters.reads.withLock { $0 } == 1)
    }

    private final class Counters: Sendable {
        let reads = Mutex(0)
        let opened = Mutex(0)
    }

    private static func feed(
        deviceID: DeviceID,
        counters: Counters,
        signals: AsyncStream<Void>
    ) async throws -> any ObservationFeed {
        let descriptor = ObservationTopicRegistry.settingsSignaledTopic(
            name: "accessibilitySettings",
            signals: { _, _ in
                counters.opened.withLock { $0 += 1 }
                return signals
            },
            recoveries: { AsyncStream { $0.finish() } },
            read: { _, _ -> Int in
                counters.reads.withLock { $0 += 1 }
                return counters.reads.withLock { $0 }
            }
        )
        return try await descriptor.makeFeed(
            ObservationKey(topic: "accessibilitySettings", deviceID: deviceID),
            ObservationClientIdentity(kind: "test", instanceID: "settings-poll")
        )
    }
}

private func eventually(_ condition: @Sendable () -> Bool) async throws {
    while !condition() { try await Task.sleep(for: .milliseconds(5)) }
}
