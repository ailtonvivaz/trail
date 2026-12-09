@testable import TrailAndroidShared
import Testing
import TrailRuntime

@Suite("Android synchronization observation gate")
struct AndroidSynchronizationObservationGateTests {
    @Test("Semantic and visual observations share one FIFO lane")
    func observationsAreSerializedFIFO() async throws {
        let gate = AndroidSynchronizationObservationGate(maximumQueuedObservations: 3)
        let probe = SynchronizationObservationProbe()

        let semantic = Task {
            try await gate.withObservation {
                await probe.run("semantic")
            }
        }
        await probe.waitUntilStarted("semantic")

        let visual = Task {
            try await gate.withObservation {
                await probe.run("visual")
            }
        }
        await waitForQueuedCount(1, in: gate)
        let nextSemantic = Task {
            try await gate.withObservation {
                await probe.run("semantic-next")
            }
        }
        await waitForQueuedCount(2, in: gate)

        #expect(await probe.started == ["semantic"])
        #expect(await probe.maximumConcurrent == 1)

        await probe.release("semantic")
        #expect(try await semantic.value == "semantic")
        await probe.waitUntilStarted("visual")
        #expect(await probe.started == ["semantic", "visual"])

        await probe.release("visual")
        #expect(try await visual.value == "visual")
        await probe.waitUntilStarted("semantic-next")
        await probe.release("semantic-next")
        #expect(try await nextSemantic.value == "semantic-next")

        #expect(await probe.started == ["semantic", "visual", "semantic-next"])
        #expect(await probe.maximumConcurrent == 1)
        #expect(await gate.snapshot() == .init(
            observationInFlight: false,
            queuedObservationCount: 0,
            isInvalidated: false
        ))
    }

    @Test("A cancelled waiter is removed without releasing the active observation")
    func queuedCancellationIsSafe() async throws {
        let gate = AndroidSynchronizationObservationGate(maximumQueuedObservations: 2)
        let probe = SynchronizationObservationProbe()

        let active = Task {
            try await gate.withObservation {
                await probe.run("active")
            }
        }
        await probe.waitUntilStarted("active")
        let cancelled = Task {
            try await gate.withObservation {
                await probe.run("cancelled")
            }
        }
        await waitForQueuedCount(1, in: gate)

        cancelled.cancel()
        do {
            _ = try await cancelled.value
            Issue.record("Expected the queued observation to be cancelled.")
        } catch is CancellationError {
            // Expected.
        }

        #expect(await gate.snapshot().observationInFlight)
        #expect(await gate.snapshot().queuedObservationCount == 0)
        #expect(await probe.started == ["active"])

        await probe.release("active")
        #expect(try await active.value == "active")
    }

    @Test("Cancelling an active capture does not release its permit before it returns")
    func activeCancellationDrainsBeforeRelease() async throws {
        let gate = AndroidSynchronizationObservationGate(maximumQueuedObservations: 1)
        let probe = SynchronizationObservationProbe()

        let active = Task {
            try await gate.withObservation {
                await probe.run("active")
            }
        }
        await probe.waitUntilStarted("active")
        let queued = Task {
            try await gate.withObservation {
                await probe.run("queued")
            }
        }
        await waitForQueuedCount(1, in: gate)

        active.cancel()
        for _ in 0 ..< 10 { await Task.yield() }
        #expect(await probe.started == ["active"])
        #expect(await gate.snapshot().observationInFlight)

        await probe.release("active")
        do {
            _ = try await active.value
            Issue.record("Expected cancellation after the active capture drained.")
        } catch is CancellationError {
            // Expected.
        }
        await probe.waitUntilStarted("queued")
        await probe.release("queued")
        #expect(try await queued.value == "queued")
        #expect(await probe.maximumConcurrent == 1)
    }

    @Test("The bounded queue rejects excess observations before their operation starts")
    func queueIsBounded() async throws {
        let gate = AndroidSynchronizationObservationGate(maximumQueuedObservations: 1)
        let probe = SynchronizationObservationProbe()

        let active = Task {
            try await gate.withObservation {
                await probe.run("active")
            }
        }
        await probe.waitUntilStarted("active")
        let queued = Task {
            try await gate.withObservation {
                await probe.run("queued")
            }
        }
        await waitForQueuedCount(1, in: gate)

        do {
            _ = try await gate.withObservation {
                await probe.run("excess")
            }
            Issue.record("Expected the bounded observation queue to reject excess work.")
        } catch let error as TrailError {
            #expect(error.code == .runnerUnavailable)
            #expect(error.retryable)
            #expect(error.details.contains(
                .init(key: "reason", value: "android_synchronization_queue_full")
            ))
        }
        #expect(await probe.started == ["active"])

        await probe.release("active")
        #expect(try await active.value == "active")
        await probe.waitUntilStarted("queued")
        await probe.release("queued")
        #expect(try await queued.value == "queued")
    }

    @Test("A failed observation releases its permit for the next capture")
    func failureReleasesPermit() async throws {
        let gate = AndroidSynchronizationObservationGate()
        let failure = TrailError(
            code: .applicationNotForeground,
            message: "The observed application is not foreground."
        )

        do {
            _ = try await gate.withObservation { () async throws -> String in
                throw failure
            }
            Issue.record("Expected the observation failure.")
        } catch let error as TrailError {
            #expect(error == failure)
        }

        #expect(try await gate.withObservation { "next" } == "next")
        #expect(!(await gate.snapshot().observationInFlight))
    }

    @Test("Close fences queued and new observations while the active capture drains")
    func closeFencesAdmission() async throws {
        let gate = AndroidSynchronizationObservationGate(maximumQueuedObservations: 2)
        let probe = SynchronizationObservationProbe()

        let active = Task {
            try await gate.withObservation {
                await probe.run("active")
            }
        }
        await probe.waitUntilStarted("active")
        let queued = Task {
            try await gate.withObservation {
                await probe.run("queued")
            }
        }
        await waitForQueuedCount(1, in: gate)

        await gate.close()
        do {
            _ = try await queued.value
            Issue.record("Expected close to fail the queued observation.")
        } catch let error as TrailError {
            #expect(error.code == .cancelled)
            #expect(error.details.contains(
                .init(key: "reason", value: "android_synchronization_closed")
            ))
        }
        do {
            _ = try await gate.withObservation { "new" }
            Issue.record("Expected close to reject a new observation.")
        } catch let error as TrailError {
            #expect(error.code == .cancelled)
        }

        #expect(await probe.started == ["active"])
        #expect(await gate.snapshot().observationInFlight)
        #expect(await gate.snapshot().isInvalidated)

        await probe.release("active")
        #expect(try await active.value == "active")
        #expect(!(await gate.snapshot().observationInFlight))
    }

    @Test("The first structural invalidation remains the terminal error")
    func structuralInvalidationIsSticky() async throws {
        let gate = AndroidSynchronizationObservationGate()
        let structural = TrailError(
            code: .protocolMismatch,
            message: "Malformed Android observation."
        )

        await gate.invalidate(with: structural)
        await gate.close()

        do {
            _ = try await gate.withObservation { "unreachable" }
            Issue.record("Expected invalidation to reject observation admission.")
        } catch let error as TrailError {
            #expect(error == structural)
        }
    }

    private func waitForQueuedCount(
        _ count: Int,
        in gate: AndroidSynchronizationObservationGate
    ) async {
        while await gate.snapshot().queuedObservationCount != count {
            await Task.yield()
        }
    }
}

private actor SynchronizationObservationProbe {
    private(set) var started: [String] = []
    private(set) var maximumConcurrent = 0
    private var activeCount = 0
    private var startWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var releaseWaiters: [String: CheckedContinuation<Void, Never>] = [:]

    func run(_ identifier: String) async -> String {
        activeCount += 1
        maximumConcurrent = max(maximumConcurrent, activeCount)
        started.append(identifier)
        let waiters = startWaiters.removeValue(forKey: identifier) ?? []
        for waiter in waiters { waiter.resume() }

        await withCheckedContinuation { continuation in
            releaseWaiters[identifier] = continuation
        }
        activeCount -= 1
        return identifier
    }

    func waitUntilStarted(_ identifier: String) async {
        guard !started.contains(identifier) else { return }
        await withCheckedContinuation { continuation in
            startWaiters[identifier, default: []].append(continuation)
        }
    }

    func release(_ identifier: String) {
        releaseWaiters.removeValue(forKey: identifier)?.resume()
    }
}
