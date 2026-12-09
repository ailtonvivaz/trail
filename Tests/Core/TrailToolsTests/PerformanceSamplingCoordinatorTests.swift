import Testing
import TrailRuntime
@testable import TrailTools

@Suite("Performance sampling coordinator")
struct PerformanceSamplingCoordinatorTests {
    @Test(
        "The same Session target owns one native delta window at a time",
        .timeLimit(.minutes(1))
    )
    func serializesIdenticalScope() async throws {
        let coordinator = PerformanceSamplingCoordinator()
        let scope = try Self.scope()
        let probe = SamplingProbe()

        let first = Task {
            try await coordinator.sample(in: scope) {
                await probe.run(result: 1)
            }
        }
        await probe.waitUntilStarted(count: 1)

        let second = Task {
            try await coordinator.sample(in: scope) {
                await probe.run(result: 2)
            }
        }

        await probe.releaseNext()
        #expect(try await first.value == 1)
        await probe.waitUntilStarted(count: 2)
        #expect(await probe.maximumConcurrentCount == 1)

        await probe.releaseNext()
        #expect(try await second.value == 2)
        #expect(await probe.maximumConcurrentCount == 1)
    }

    @Test(
        "A cancelled queued caller never enters native sampling",
        .timeLimit(.minutes(1))
    )
    func removesCancelledWaiter() async throws {
        let coordinator = PerformanceSamplingCoordinator()
        let scope = try Self.scope()
        let probe = SamplingProbe()

        let active = Task {
            try await coordinator.sample(in: scope) {
                await probe.run(result: 1)
            }
        }
        await probe.waitUntilStarted(count: 1)

        let cancelled = Task {
            try await coordinator.sample(in: scope) {
                await probe.run(result: 2)
            }
        }
        cancelled.cancel()

        await probe.releaseNext()
        #expect(try await active.value == 1)
        do {
            _ = try await cancelled.value
            Issue.record("Expected queued performance sampling cancellation")
        } catch is CancellationError {
            // Expected. The cancelled caller must neither start nor invent a sample.
        }

        #expect(await probe.startedCount == 1)
        #expect(await probe.maximumConcurrentCount == 1)
    }

    private static func scope() throws -> PerformanceSamplingScope {
        PerformanceSamplingScope(
            deviceID: try DeviceID(
                namespace: .iOSSimulator,
                nativeIdentifier: "PERFORMANCE-COORDINATOR-TEST"
            ),
            sessionID: "performance-session",
            generation: 7,
            bootIdentity: "performance-boot",
            target: .explicitProcess(42)
        )
    }
}

private actor SamplingProbe {
    private struct StartWaiter {
        let count: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private var startWaiters: [StartWaiter] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var currentCount = 0
    private(set) var startedCount = 0
    private(set) var maximumConcurrentCount = 0

    func run(result: Int) async -> Int {
        startedCount += 1
        currentCount += 1
        maximumConcurrentCount = max(maximumConcurrentCount, currentCount)
        resumeSatisfiedStartWaiters()

        await withCheckedContinuation { continuation in
            releaseContinuations.append(continuation)
        }
        currentCount -= 1
        return result
    }

    func waitUntilStarted(count: Int) async {
        guard startedCount < count else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(StartWaiter(count: count, continuation: continuation))
        }
    }

    func releaseNext() {
        guard !releaseContinuations.isEmpty else {
            Issue.record("No performance sample was waiting for release")
            return
        }
        releaseContinuations.removeFirst().resume()
    }

    private func resumeSatisfiedStartWaiters() {
        var pending: [StartWaiter] = []
        for waiter in startWaiters {
            if startedCount >= waiter.count {
                waiter.continuation.resume()
            } else {
                pending.append(waiter)
            }
        }
        startWaiters = pending
    }
}
