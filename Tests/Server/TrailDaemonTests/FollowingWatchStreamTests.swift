import Foundation
import Synchronization
import Testing
import TrailRuntime
@testable import TrailDaemon

@Suite("Following watch stream")
struct FollowingWatchStreamTests {
    @Test("A watched stretch that ends is replaced by the next one on the same stream")
    func endedStretchIsFollowed() async throws {
        let first = try FakeStretch(generation: 1, events: [.statistics(Self.statistics(frames: 1))])
        let second = try FakeStretch(generation: 2, events: [.statistics(Self.statistics(frames: 2))])
        let opens = Counter()
        let stream = FollowingWatchStream.make(first: first.stream) {
            let count = opens.increment()
            if count == 1 { return second.stream }
            throw TrailError(code: .protocolMismatch, message: "No more stretches.", retryable: false)
        }

        #expect(try await stream.next() == .statistics(Self.statistics(frames: 1)))
        #expect(try await stream.next() == .statistics(Self.statistics(frames: 2)))
        let terminal = await #expect(throws: ScreenStreamTerminal.self) { _ = try await stream.next() }
        #expect(terminal?.error.code == .protocolMismatch)
        #expect(first.isClosed)
        #expect(second.isClosed)
        #expect(opens.value == 2)
        await stream.close()
    }

    @Test("A stretch failing without a retry ends the stream and opens nothing more")
    func nonRetryableFailureEnds() async throws {
        let failure = TrailError(code: .protocolMismatch, message: "Bad frame.", retryable: false)
        let first = try FakeStretch(generation: 1, events: [], failure: .producerFailure(failure))
        let opens = Counter()
        let stream = FollowingWatchStream.make(first: first.stream) {
            _ = opens.increment()
            throw CancellationError()
        }

        let terminal = await #expect(throws: ScreenStreamTerminal.self) { _ = try await stream.next() }
        #expect(terminal?.error.code == .protocolMismatch)
        #expect(opens.value == 0)
        await stream.close()
        #expect(first.isClosed)
    }

    @Test("Closing while the next stretch opens cancels the open and ends the stream")
    func closeDuringOpenCancels() async throws {
        let first = try FakeStretch(generation: 1, events: [])
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let stream = FollowingWatchStream.make(first: first.stream) {
            startedContinuation.yield()
            try await Task.sleep(for: .seconds(3600))
            throw TrailError(code: .timeout, message: "Never opens.")
        }

        async let ended = stream.next()
        for await _ in started { break }
        await stream.close()
        #expect(try await ended == nil)
        #expect(first.isClosed)
    }

    private static func statistics(frames: UInt64) throws -> ScreenStreamStatistics {
        ScreenStreamStatistics(
            sampledAtMonotonicNanoseconds: frames,
            epoch: try ScreenStreamEpoch(rawValue: 1),
            producer: ScreenStreamProducerStatistics(
                capturedFrameCount: frames,
                encodedFrameCount: frames,
                keyframeCount: 1,
                encodedByteCount: 128
            ),
            subscriber: ScreenStreamSubscriberStatistics()
        )
    }
}

/// One watched stretch: hands out its events, then ends (or fails), and records its close.
private final class FakeStretch: Sendable {
    private struct State: Sendable {
        var events: [ScreenStreamEvent]
        var closed = false
    }

    private final class Box: Sendable {
        let state: Mutex<State>
        init(_ events: [ScreenStreamEvent]) { state = Mutex(State(events: events)) }
    }

    let stream: ScreenStream
    private let box: Box

    var isClosed: Bool { box.state.withLock { $0.closed } }

    init(generation: UInt64, events: [ScreenStreamEvent], failure: ScreenStreamTerminal? = nil) throws {
        let box = Box(events)
        self.box = box
        stream = ScreenStream(
            streamID: "stretch-\(generation)",
            deviceID: try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "example"),
            sessionID: "session-\(generation)",
            generation: generation,
            next: { () async throws(ScreenStreamTerminal) -> ScreenStreamEvent? in
                if let event = box.state.withLock({ $0.events.isEmpty ? nil : $0.events.removeFirst() }) {
                    return event
                }
                if let failure { throw failure }
                return nil
            },
            requestKeyframe: {},
            close: { box.state.withLock { $0.closed = true } }
        )
    }
}

private final class Counter: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func increment() -> Int { count.withLock { $0 += 1; return $0 } }
}
