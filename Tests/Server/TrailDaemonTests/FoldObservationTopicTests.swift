import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Fold observation topic", .timeLimit(.minutes(1)))
struct FoldObservationTopicTests {
    /// Long enough to never fire inside a test.
    private static let never: Duration = .seconds(3_600)

    @Test("The safety interval is only a net on both platforms: every change has an event")
    func safetyIntervals() {
        #expect(ObservationTopicRegistry.foldSafetyInterval(for: .iOSSimulator) == .seconds(30))
        #expect(ObservationTopicRegistry.foldSafetyInterval(for: .androidEmulator) == .seconds(30))
    }

    @Test("A key without a device is refused")
    func refusesKeyWithoutDevice() async throws {
        let descriptor = ObservationTopicRegistry.foldTopic(
            safetyInterval: { _ in Self.never },
            signals: { _ in AsyncStream<Void> { $0.finish() } },
            read: { _ in 0 }
        )
        #expect(descriptor.name == "fold")
        #expect(descriptor.topicClass == .state)
        #expect(descriptor.scope == .device)
        await #expect(throws: TrailError.self) {
            _ = try await descriptor.makeFeed(
                ObservationKey(topic: "fold"),
                ObservationClientIdentity(kind: "test", instanceID: "fold")
            )
        }
    }

    @Test("Reads at start and again on the device's fold signal, with no timer")
    func readsOnSignal() async throws {
        let fold = FakeFold()
        let (signals, signal) = AsyncStream<Void>.makeStream()
        let opened = Mutex<[DeviceID]>([])
        let descriptor = ObservationTopicRegistry.foldTopic(
            safetyInterval: { _ in Self.never },
            debounce: .milliseconds(1),
            signals: { deviceID in
                opened.withLock { $0.append(deviceID) }
                return signals
            },
            read: { _ in fold.read() }
        )
        let deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "emulator-5560")
        let bodies = try await Self.run(descriptor, deviceID: deviceID)
        defer { bodies.stop() }

        #expect(try Self.data(await bodies.next()) == 0)
        // Signals open before the first read, so `opened` already holds the device.
        #expect(opened.withLock { $0 } == [deviceID])

        fold.set(75)
        signal.yield()
        #expect(try Self.data(await bodies.next()) == 75)
        #expect(fold.reads == 2)
    }

    @Test("A device that cannot signal is re-read on the safety interval")
    func safetyWithoutSignal() async throws {
        let fold = FakeFold()
        let descriptor = ObservationTopicRegistry.foldTopic(
            safetyInterval: { _ in .milliseconds(20) },
            signals: { _ in
                throw TrailError(code: .capabilityUnavailable, message: "This device has no hinge.")
            },
            read: { _ in fold.read() }
        )
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
        let bodies = try await Self.run(descriptor, deviceID: deviceID)
        defer { bodies.stop() }

        _ = await bodies.next()
        fold.set(180)
        #expect(try Self.data(await bodies.next()) == 180)
    }

    @Test("A fold signal that ends (Session retired, device restarted) is opened again")
    func reopensEndedSignal() async throws {
        let fold = FakeFold()
        let (live, signal) = AsyncStream<Void>.makeStream()
        let opened = SignalCounter()
        let descriptor = ObservationTopicRegistry.foldTopic(
            safetyInterval: { _ in Self.never },
            debounce: .milliseconds(1),
            signalRetry: SignaledObservationRetry(initial: .milliseconds(5), maximum: .milliseconds(20)),
            signals: { _ in
                let attempt = opened.increment()
                return attempt == 1 ? AsyncStream<Void> { $0.finish() } : live
            },
            read: { _ in fold.read() }
        )
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: UUID().uuidString)
        let bodies = try await Self.run(descriptor, deviceID: deviceID)
        defer { bodies.stop() }

        _ = await bodies.next()
        await opened.waitFor(2)
        fold.set(90)
        signal.yield()
        #expect(try Self.data(await bodies.next()) == 90)
    }

    private static func run(_ descriptor: ObservationTopicDescriptor, deviceID: DeviceID) async throws -> FeedBodies {
        let feed = try await descriptor.makeFeed(
            ObservationKey(topic: "fold", deviceID: deviceID),
            ObservationClientIdentity(kind: "test", instanceID: "fold")
        )
        let bodies = FeedBodies()
        bodies.start(Task {
            try await feed.run { body in bodies.append(body) }
        })
        return bodies
    }

    /// The `data` of an available reading.
    private static func data(_ body: Data?) throws -> Int? {
        let body = try #require(body)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["state"] as? String == "available")
        return object["data"] as? Int
    }
}

/// Counts signal-open attempts and wakes waiters without polling.
private final class SignalCounter: Sendable {
    private struct State {
        var count = 0
        var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    func increment() -> Int {
        let (count, ready) = state.withLock { state -> (Int, [CheckedContinuation<Void, Never>]) in
            state.count += 1
            var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
            var resumed: [CheckedContinuation<Void, Never>] = []
            for waiter in state.waiters {
                if state.count >= waiter.target {
                    resumed.append(waiter.continuation)
                } else {
                    remaining.append(waiter)
                }
            }
            state.waiters = remaining
            return (state.count, resumed)
        }
        for continuation in ready { continuation.resume() }
        return count
    }

    func waitFor(_ count: Int) async {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> Bool in
                if state.count >= count { return true }
                state.waiters.append((count, continuation))
                return false
            }
            if ready { continuation.resume() }
        }
    }
}

/// The fold a read looks at (its hinge angle), and how many reads it took.
private final class FakeFold: Sendable {
    private let state = Mutex((angle: 0, reads: 0))

    func set(_ angle: Int) {
        state.withLock { $0.angle = angle }
    }

    func read() -> Int {
        state.withLock { state in
            state.reads += 1
            return state.angle
        }
    }

    var reads: Int { state.withLock { $0.reads } }
}

/// What a running feed emitted, in order, and its task.
private final class FeedBodies: Sendable {
    private let stream: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let task = Mutex<Task<Void, any Error>?>(nil)

    init() {
        (stream, continuation) = AsyncStream<Data>.makeStream()
    }

    func start(_ running: Task<Void, any Error>) {
        task.withLock { $0 = running }
    }

    func append(_ body: Data) {
        continuation.yield(body)
    }

    func next() async -> Data? {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }

    func stop() {
        task.withLock { $0 }?.cancel()
        continuation.finish()
    }
}
