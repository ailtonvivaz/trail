import Foundation
import Synchronization
import Testing
@testable import TrailIOSDevice

@Suite("Shared readings of a physical iPhone's large tables", .timeLimit(.minutes(1)))
struct IOSDeviceSharedReadsTests {
    @Test("Callers that arrive while a reading runs share it; a later caller reads again")
    func singleFlightSharesARunningReading() async throws {
        let flight = IOSDeviceSingleFlight<Int>()
        let gate = Gate()
        let reads = Mutex(0)
        let read: @Sendable () async throws -> Int = {
            let count = reads.withLock { value -> Int in
                value += 1
                return value
            }
            await gate.wait()
            return count
        }
        async let first = flight.run(read)
        try await waitUntil { reads.withLock { $0 } == 1 }
        async let second = flight.run(read)
        async let third = flight.run(read)
        // The gate opens once both later callers joined the running reading, never after a fixed delay.
        try await waitUntil { flight.joinedCallersForTesting() == 2 }
        gate.open()
        let results = try await [first, second, third]
        #expect(results.map(\.value) == [1, 1, 1])
        #expect(results.filter(\.joined).count == 2)
        #expect(reads.withLock { $0 } == 1)

        let later = try await flight.run { 7 }
        #expect(later.value == 7)
        #expect(!later.joined)
    }

    @Test("A reading that began before Trail changed the device is not shared after the change")
    func epochSeparatesFlights() async throws {
        let flight = IOSDeviceSingleFlight<Int>()
        let gate = Gate()
        let reads = Mutex(0)
        let read: @Sendable () async throws -> Int = {
            let count = reads.withLock { value -> Int in
                value += 1
                return value
            }
            await gate.wait()
            return count
        }
        async let before = flight.run(epoch: 0, read)
        try await waitUntil { reads.withLock { $0 } == 1 }
        async let after = flight.run(epoch: 1, read)
        try await waitUntil { reads.withLock { $0 } == 2 }
        gate.open()
        let results = try await [before, after]
        #expect(results.map(\.value) == [1, 2])
        #expect(results.allSatisfy { !$0.joined })
    }

    @Test("A foreground reading with other application processes than the one before signals a change")
    func applicationProcessChangeSignals() async throws {
        let base = FakeIOSDeviceServices()
        let reads = IOSDeviceSharedReads(base: base, udid: "00008140-001A2B3C4D5E801C")
        let changes = reads.applicationProcessChanges()
        var iterator = changes.makeAsyncIterator()
        base.update { $0.foregroundProcesses = [.init(pid: 10, isApplication: true)] }
        _ = try await reads.foregroundProcesses()
        // Same set, and a non-application process: no change.
        base.update { $0.foregroundProcesses = [.init(pid: 10, isApplication: true), .init(pid: 11, isApplication: false)] }
        _ = try await reads.foregroundProcesses()
        base.update { $0.foregroundProcesses = [.init(pid: 12, isApplication: true)] }
        _ = try await reads.foregroundProcesses()
        reads.finish()
        var signals = 0
        while await iterator.next() != nil { signals += 1 }
        #expect(signals == 1)
        #expect(reads.readCount(.foregroundProcesses) == 3)
    }

    @Test("Casts to other service protocols see the generation under the shared reader")
    func baseUnwrapsForInvoking() {
        let base = FakeIOSDeviceServices()
        let reads = IOSDeviceSharedReads(base: base, udid: "x")
        #expect(IOSDeviceSharedReads.base(of: reads) is any IOSCoreDeviceInvoking)
        #expect(!((reads as any IOSDeviceServices) is any IOSCoreDeviceInvoking))
    }
}

private final class Gate: Sendable {
    private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func wait() async {
        await withCheckedContinuation { continuation in
            let resume = state.withLock { state -> Bool in
                if state.open { return true }
                state.waiters.append(continuation)
                return false
            }
            if resume { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.open = true
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}

private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("condition never held")
}
