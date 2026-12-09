import Foundation
import Testing
import TrailClient
@testable import TrailAppUI

@Suite("Rotation lock controller")
@MainActor
struct RotationLockControllerTests {
    @Test("A cancelled change does not clear the pending value of the change that replaced it")
    func supersededChangeKeepsPending() async throws {
        let service = GatedRotationLockService()
        let controller = RotationLockController(deviceID: "android-device:moto", service: service)
        controller.start()
        defer { controller.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while controller.state == nil, ContinuousClock.now < deadline { await Task.yield() }
        try #require(controller.state != nil)

        controller.setAutomatic(false)
        #expect(controller.automatic == false)
        // The first change has to be at the device before the second replaces it: cancelled before it
        // started, it never reaches the service and the second takes its call index (the suite hung
        // here under load).
        #expect(try await service.started.next() == 0)
        controller.setAutomatic(true)
        #expect(controller.automatic == true)
        #expect(try await service.started.next() == 1)

        // The first call ends cancelled (the service honours cancellation); the second still flies.
        #expect(try await service.ended.next() == 0)
        // Lets the first task's tail run (the controller's catch) before looking at the pending value.
        for _ in 0..<20 { await Task.yield() }
        #expect(controller.pendingAutomatic == true)
        #expect(controller.automatic == true)

        service.release(call: 1, with: DeviceRotationLockState(automatic: true, changedByTrail: false, lockedTurns: nil))
        #expect(try await service.ended.next() == 1)
        for _ in 0..<20 { await Task.yield() }
        #expect(controller.pendingAutomatic == nil)
        #expect(controller.state?.automatic == true)
    }
}

/// Call indexes in arrival order; `next()` fails after a deadline instead of waiting forever.
private final class CallLog: @unchecked Sendable {
    struct TimedOut: Error {}

    private let lock = NSLock()
    private var values: [Int] = []
    private var waiter: (token: Int, continuation: CheckedContinuation<Int, any Error>)?
    private var tokens = 0

    func append(_ value: Int) {
        let waiting: CheckedContinuation<Int, any Error>? = lock.withLock {
            if let waiter { self.waiter = nil; return waiter.continuation }
            values.append(value)
            return nil
        }
        waiting?.resume(returning: value)
    }

    func next(timeout: Duration = .seconds(5)) async throws -> Int {
        try await withCheckedThrowingContinuation { continuation in
            let ready: (value: Int?, token: Int) = lock.withLock {
                if !values.isEmpty { return (values.removeFirst(), 0) }
                tokens += 1
                waiter = (tokens, continuation)
                return (nil, tokens)
            }
            if let value = ready.value { continuation.resume(returning: value); return }
            Task {
                try? await Task.sleep(for: timeout)
                let expired: CheckedContinuation<Int, any Error>? = self.lock.withLock {
                    guard let waiter = self.waiter, waiter.token == ready.token else { return nil }
                    self.waiter = nil
                    return waiter.continuation
                }
                expired?.resume(throwing: TimedOut())
            }
        }
    }
}

/// A rotation lock service whose changes wait until the test releases them; a cancelled call ends
/// by throwing, like the real one.
private final class GatedRotationLockService: RotationLockServicing, @unchecked Sendable {
    private struct Gate {
        let stream: AsyncStream<DeviceRotationLockState>
        let continuation: AsyncStream<DeviceRotationLockState>.Continuation
    }

    private let lock = NSLock()
    private var gates: [Int: Gate] = [:]
    private var nextCall = 0
    /// The index of each change call as it reaches the service.
    let started = CallLog()
    /// The index of each change call as it ends (returned or cancelled).
    let ended = CallLog()

    func release(call: Int, with state: DeviceRotationLockState) {
        let gate = lock.withLock { gates[call] }
        gate?.continuation.yield(state)
        gate?.continuation.finish()
    }

    func setRotationLock(deviceID: String, automatic: Bool) async throws -> DeviceRotationLockState {
        let (index, gate) = lock.withLock { () -> (Int, Gate) in
            let (stream, continuation) = AsyncStream<DeviceRotationLockState>.makeStream()
            let index = nextCall
            nextCall += 1
            let gate = Gate(stream: stream, continuation: continuation)
            gates[index] = gate
            return (index, gate)
        }
        started.append(index)
        defer { ended.append(index) }
        for await state in gate.stream {
            return state
        }
        try Task.checkCancellation()
        throw CancellationError()
    }

    func observeRotationLock(
        deviceID: String
    ) async -> AsyncThrowingStream<AppObserved<Result<DeviceRotationLockState, any Error>>, any Error> {
        let (stream, continuation) = AsyncThrowingStream<
            AppObserved<Result<DeviceRotationLockState, any Error>>, any Error
        >.makeStream()
        continuation.yield(.value(.success(DeviceRotationLockState(automatic: true, changedByTrail: false, lockedTurns: nil))))
        return stream
    }
}
