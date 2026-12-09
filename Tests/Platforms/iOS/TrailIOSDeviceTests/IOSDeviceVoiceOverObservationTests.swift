import Foundation
import Synchronization
import Testing
@testable import TrailIOSDevice

/// The B24 / G1 observation: VoiceOver read once, then only when the device pushes `cache.vot`. Fakes only.
@Suite("Physical device VoiceOver observation", .timeLimit(.minutes(1)))
struct IOSDeviceVoiceOverObservationTests {
    private struct ReadFailure: Error {}

    private final class FakeChannel: IOSDeviceChannel, Sendable {
        let closed = Mutex(0)
        func close() async throws { closed.withLock { $0 += 1 } }
    }

    /// The device side: what `getvoiceover` answers, how many reads and opens happened, and the notification push.
    private final class Device: Sendable {
        private struct State {
            var enabled = false
            var failReads = false
            var failOpen = false
            var reads = 0
            var opens = 0
            var handler: (@Sendable (IOSDeviceChannelEvent) -> Void)?
        }

        private let state = Mutex(State())
        let channel = FakeChannel()

        var reads: Int { state.withLock { $0.reads } }
        var opens: Int { state.withLock { $0.opens } }

        func set(enabled: Bool) { state.withLock { $0.enabled = enabled } }
        func set(failReads: Bool) { state.withLock { $0.failReads = failReads } }
        func set(failOpen: Bool) { state.withLock { $0.failOpen = failOpen } }

        func read() async throws -> Bool {
            try state.withLock { state in
                state.reads += 1
                if state.failReads { throw ReadFailure() }
                return state.enabled
            }
        }

        func open(_ handler: @escaping @Sendable (IOSDeviceChannelEvent) -> Void) async throws -> any IOSDeviceChannel {
            try state.withLock { state in
                state.opens += 1
                if state.failOpen { throw IOSDeviceServiceFailure.unsupported("no notifications") }
                state.handler = handler
            }
            return channel
        }

        /// What the generation's thread does when the device posts `cache.vot`.
        func notify() {
            let handler = state.withLock { $0.handler }
            handler?(.element(Data(#"{"name":"com.apple.accessibility.cache.vot"}"#.utf8)))
        }

        func end() {
            let handler = state.withLock { $0.handler }
            handler?(.ended(nil))
        }
    }

    private func observation(_ device: Device) -> IOSDeviceVoiceOverObservation {
        IOSDeviceVoiceOverObservation(
            device: "udid",
            read: { try await device.read() },
            open: { events in try await device.open(events) }
        )
    }

    private func eventually(_ condition: @Sendable () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test("First use opens the channel and reads once; later uses read nothing")
    func firstUseReadsOnce() async throws {
        let device = Device()
        device.set(enabled: true)
        let observation = observation(device)
        #expect(await observation.current() == true)
        #expect(await observation.current() == true)
        #expect(await observation.current() == true)
        #expect(device.reads == 1)
        #expect(device.opens == 1)
    }

    @Test("A notification triggers exactly one read, and the next answer follows it")
    func notificationReadsOnce() async throws {
        let device = Device()
        let observation = observation(device)
        #expect(await observation.current() == false)
        device.set(enabled: true)
        device.notify()
        try await eventually { device.reads == 2 }
        // The read is counted before its answer is applied: wait for the answer, not the counter.
        var answer = await observation.current()
        for _ in 0..<200 where answer != true {
            try await Task.sleep(for: .milliseconds(5))
            answer = await observation.current()
        }
        #expect(answer == true)
        try await Task.sleep(for: .milliseconds(50))
        #expect(device.reads == 2)
    }

    @Test("No notification, no read: the answer stays cached however often it is asked")
    func noReadWithoutNotification() async throws {
        let device = Device()
        let observation = observation(device)
        _ = await observation.current()
        device.set(enabled: true)
        for _ in 0..<5 { _ = await observation.current() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(device.reads == 1)
        #expect(await observation.current() == false)
    }

    @Test("A failed read is logged and answers nil, never thrown; the next use reads again")
    func failedReadIsNotThrown() async throws {
        let device = Device()
        device.set(failReads: true)
        let observation = observation(device)
        #expect(await observation.current() == nil)
        #expect(device.reads == 1)
        device.set(failReads: false)
        device.set(enabled: true)
        #expect(await observation.current() == true)
        #expect(device.reads == 2)
    }

    @Test("A failed read after a notification leaves the answer unknown, then the next use reads")
    func failedReadAfterNotification() async throws {
        let device = Device()
        let observation = observation(device)
        _ = await observation.current()
        device.set(failReads: true)
        device.notify()
        try await eventually { device.reads == 2 }
        try await Task.sleep(for: .milliseconds(50))
        device.set(failReads: false)
        device.set(enabled: true)
        #expect(await observation.current() == true)
        #expect(device.reads == 3)
    }

    @Test("Write-through updates the answer without reading")
    func writeThrough() async throws {
        let device = Device()
        let observation = observation(device)
        #expect(await observation.current() == false)
        observation.record(true)
        #expect(await observation.current() == true)
        observation.record(false)
        #expect(await observation.current() == false)
        #expect(device.reads == 1)
    }

    @Test("A change signals once; the same value again does not")
    func changesSignal() async throws {
        let device = Device()
        let observation = observation(device)
        _ = await observation.current()
        let changes = await observation.changes()
        let seen = Mutex(0)
        let task = Task {
            for await _ in changes { seen.withLock { $0 += 1 } }
        }
        defer { task.cancel() }
        observation.record(false)
        try await Task.sleep(for: .milliseconds(50))
        #expect(seen.withLock { $0 } == 0)
        observation.record(true)
        try await eventually { seen.withLock { $0 } == 1 }
    }

    @Test("The channel ending makes the answer unknown; the next use opens it again and reads once")
    func channelEndReopens() async throws {
        let device = Device()
        let observation = observation(device)
        _ = await observation.current()
        device.end()
        device.set(enabled: true)
        #expect(await observation.current() == true)
        #expect(device.opens == 2)
        #expect(device.reads == 2)
    }

    @Test("A channel that cannot open is logged; VoiceOver is then read on every use, never cached")
    func openFailureReadsEveryTime() async throws {
        let device = Device()
        device.set(failOpen: true)
        let observation = observation(device)
        #expect(await observation.current() == false)
        device.set(enabled: true)
        #expect(await observation.current() == true)
        #expect(device.reads == 2)
    }

    @Test("Close closes the channel and ends the change streams")
    func closeEndsEverything() async throws {
        let device = Device()
        let observation = observation(device)
        _ = await observation.current()
        let changes = await observation.changes()
        await observation.close()
        #expect(device.channel.closed.withLock { $0 } == 1)
        var count = 0
        for await _ in changes { count += 1 }
        #expect(count == 0)
    }
}
