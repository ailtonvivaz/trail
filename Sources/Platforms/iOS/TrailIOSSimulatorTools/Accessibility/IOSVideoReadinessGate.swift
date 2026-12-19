import Dispatch
import Synchronization
import TrailIOSSimulator

/// Admission happens before the shared translator's actor hop. A request from
/// any simulator takes precedence, even while a different device is recording.
final class IOSVideoReadinessGate: Sendable {
    private struct State {
        var interactive = 0
        var video: IOSVideoReadinessBudget?
    }

    private let state = Mutex(State())

    func interactive<Result: Sendable>(_ read: () async throws -> Result) async rethrows -> Result {
        let video = state.withLock { state in
            state.interactive += 1
            return state.video
        }
        video?.finish()
        defer { state.withLock { $0.interactive -= 1 } }
        return try await read()
    }

    func sample(
        _ read: @escaping @Sendable () async -> IOSAccessibilityTree?
    ) async throws -> IOSAccessibilityTree? {
        try Task.checkCancellation()
        let budget = IOSVideoReadinessBudget()
        let admitted = state.withLock { state in
            guard state.interactive == 0, state.video == nil else { return false }
            state.video = budget
            return true
        }
        guard admitted else { return nil }

        // A synchronous framework call cannot be cancelled. Release the caller
        // at the deadline but keep the slot until that traversal actually exits.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: budget.deadline) { [weak budget] in
            budget?.finish()
        }
        // A traversal is many short round trips to the guest. Use the normal
        // request queue and yield to interactive work through the gate.
        let worker = Task(priority: .medium) {
            defer { state.withLock { $0.video = nil } }
            let tree = await IOSVideoReadinessBudget.$current.withValue(budget) { await read() }
            budget.finish(tree)
        }
        defer {
            budget.finish()
            worker.cancel()
        }
        var iterator = budget.result.makeAsyncIterator()
        let tree = await iterator.next()
        try Task.checkCancellation()
        return DispatchTime.now() < budget.deadline ? tree : nil
    }
}

/// One traversal, including time spent waiting for the actor. The synchronous
/// translation callback also holds this budget through its own bridge token.
final class IOSVideoReadinessBudget: Sendable {
    @TaskLocal static var current: IOSVideoReadinessBudget?
    let deadline: DispatchTime
    let result: AsyncStream<IOSAccessibilityTree>
    private let continuation: AsyncStream<IOSAccessibilityTree>.Continuation
    private let finished = Mutex(false)

    init(start: DispatchTime = .now()) {
        deadline = start + .milliseconds(300)
        let stream = AsyncStream.makeStream(of: IOSAccessibilityTree.self)
        result = stream.stream
        continuation = stream.continuation
    }

    func requestDeadline(at now: DispatchTime = .now()) -> DispatchTime? {
        guard now < deadline, !finished.withLock({ $0 }) else { return nil }
        return min(deadline, now + .milliseconds(20))
    }

    func check() throws {
        guard requestDeadline() != nil, !Task.isCancelled else { throw CancellationError() }
    }

    func finish(_ tree: IOSAccessibilityTree? = nil) {
        let first = finished.withLock { done in
            guard !done else { return false }
            done = true
            return true
        }
        guard first else { return }
        if let tree, DispatchTime.now() < deadline { continuation.yield(tree) }
        continuation.finish()
    }
}
