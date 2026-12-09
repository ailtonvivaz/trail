import Foundation
import Logging
import MCP
import Testing
import TrailLogging

@testable import TrailMCP

@Suite("TrailMCP stdio lifecycle", .timeLimit(.minutes(1)))
struct TrailMCPServiceTests {
    @Test("EOF completion starts, waits, and stops exactly once")
    func eofCompletion() async throws {
        let server = LifecycleServerFake(waitBehavior: .returns)
        let service = TrailMCPService(
            server: server,
            transport: LifecycleTransportFake(),
            logger: testLogger()
        )

        try await service.runStdio()

        let state = await server.state()
        #expect(state.startCount == 1)
        #expect(state.waitCount == 1)
        #expect(state.stopCount == 1)
    }

    @Test("task cancellation gracefully stops exactly once")
    func cancellation() async throws {
        let server = LifecycleServerFake(waitBehavior: .untilStopped)
        let service = TrailMCPService(
            server: server,
            transport: LifecycleTransportFake(),
            logger: testLogger()
        )

        let task = Task {
            try await service.runStdio()
        }

        await waitUntilStarted(server)
        task.cancel()
        try await task.value

        let state = await server.state()
        #expect(state.startCount == 1)
        #expect(state.waitCount == 1)
        #expect(state.stopCount == 1)
        #expect(state.completedStopCount == 1)
    }

    @Test("cancellation during start waits for completed stop before returning")
    func cancellationDuringStart() async throws {
        let server = LifecycleServerFake(
            waitBehavior: .untilStopped,
            waitsForStartRelease: true,
            waitsForStopRelease: true
        )
        let service = TrailMCPService(
            server: server,
            transport: LifecycleTransportFake(),
            logger: testLogger()
        )
        let completion = CompletionState()

        let task = Task {
            try await service.runStdio()
        }
        let completionObserver = Task {
            _ = await task.result
            await completion.markCompleted()
        }

        await server.waitUntil { $0.startCount == 1 }
        task.cancel()
        await server.releaseStart()
        await server.waitUntil { $0.stopCount == 1 }

        await Task.yield()
        #expect(await completion.isCompleted == false)

        await server.releaseStop()
        try await task.value
        _ = await completionObserver.result

        let state = await server.state()
        #expect(state.startCount == 1)
        #expect(state.stopCount == 1)
        #expect(state.completedStopCount == 1)
        #expect(await completion.isCompleted)
    }

    @Test("startup failure is preserved after one cleanup")
    func startupFailure() async throws {
        let server = LifecycleServerFake(
            waitBehavior: .returns,
            startError: LifecycleTestError.startFailed
        )
        let service = TrailMCPService(
            server: server,
            transport: LifecycleTransportFake(),
            logger: testLogger()
        )

        await #expect(throws: LifecycleTestError.startFailed) {
            try await service.runStdio()
        }

        let state = await server.state()
        #expect(state.startCount == 1)
        #expect(state.waitCount == 0)
        #expect(state.stopCount == 1)
        #expect(state.completedStopCount == 1)
    }

    @Test("startup cancellation is a fatal startup error")
    func startupCancellation() async throws {
        let server = LifecycleServerFake(
            waitBehavior: .returns,
            startError: CancellationError()
        )
        let service = TrailMCPService(
            server: server,
            transport: LifecycleTransportFake(),
            logger: testLogger()
        )

        await #expect(throws: CancellationError.self) {
            try await service.runStdio()
        }

        let state = await server.state()
        #expect(state.startCount == 1)
        #expect(state.waitCount == 0)
        #expect(state.stopCount == 1)
        #expect(state.completedStopCount == 1)
    }

    private func waitUntilStarted(_ server: LifecycleServerFake) async {
        await server.waitUntil { $0.waitCount == 1 }
    }

    private func testLogger() -> TrailLogger {
        TrailLogger(.mcp, "tests")
    }
}

private enum LifecycleTestError: Error, Equatable {
    case startFailed
}

private actor LifecycleServerFake: TrailMCPServing {
    enum WaitBehavior: Sendable {
        case returns
        case untilStopped
    }

    struct State: Sendable {
        var startCount = 0
        var waitCount = 0
        var stopCount = 0
        var completedStopCount = 0
    }

    private let waitBehavior: WaitBehavior
    private let startError: (any Error)?
    private let waitsForStartRelease: Bool
    private let waitsForStopRelease: Bool
    private var snapshot = State() {
        didSet { resumeSatisfiedWaiters() }
    }
    private var stateWaiters: [(condition: @Sendable (State) -> Bool, continuation: CheckedContinuation<Void, Never>)] = []
    private let stopped: AsyncStream<Void>
    private let stoppedContinuation: AsyncStream<Void>.Continuation
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var stopWaiter: CheckedContinuation<Void, Never>?

    init(
        waitBehavior: WaitBehavior,
        startError: (any Error)? = nil,
        waitsForStartRelease: Bool = false,
        waitsForStopRelease: Bool = false
    ) {
        self.waitBehavior = waitBehavior
        self.startError = startError
        self.waitsForStartRelease = waitsForStartRelease
        self.waitsForStopRelease = waitsForStopRelease
        (stopped, stoppedContinuation) = AsyncStream.makeStream(of: Void.self)
    }

    func start(transport _: any Transport) async throws {
        snapshot.startCount += 1
        if waitsForStartRelease {
            await withCheckedContinuation { continuation in
                startWaiter = continuation
            }
        }
        if let startError {
            throw startError
        }
    }

    func waitUntilCompleted() async {
        snapshot.waitCount += 1
        guard waitBehavior == .untilStopped else {
            return
        }
        for await _ in stopped {}
    }

    func stop() async {
        snapshot.stopCount += 1
        if waitsForStopRelease {
            await withCheckedContinuation { continuation in
                stopWaiter = continuation
            }
        }
        snapshot.completedStopCount += 1
        stoppedContinuation.finish()
    }

    func releaseStart() {
        startWaiter?.resume()
        startWaiter = nil
    }

    func releaseStop() {
        stopWaiter?.resume()
        stopWaiter = nil
    }

    func state() -> State {
        snapshot
    }

    /// Suspends until the lifecycle state satisfies `condition`; resumed by the state change itself.
    func waitUntil(_ condition: @escaping @Sendable (State) -> Bool) async {
        guard !condition(snapshot) else { return }
        await withCheckedContinuation { continuation in
            stateWaiters.append((condition, continuation))
        }
    }

    private func resumeSatisfiedWaiters() {
        let ready = stateWaiters.filter { $0.condition(snapshot) }
        stateWaiters.removeAll { $0.condition(snapshot) }
        for waiter in ready { waiter.continuation.resume() }
    }
}

private actor CompletionState {
    private(set) var isCompleted = false

    func markCompleted() {
        isCompleted = true
    }
}

private actor LifecycleTransportFake: Transport {
    nonisolated let logger = Logging.Logger(label: "dev.trail.mcp.transport-tests") { _ in
        SwiftLogNoOpLogHandler()
    }

    func connect() async throws {}
    func disconnect() async {}
    func send(_: Data) async throws {}

    func receive() -> AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream { continuation in
            continuation.finish()
        }
    }
}
