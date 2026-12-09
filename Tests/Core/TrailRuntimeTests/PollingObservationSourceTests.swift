import Foundation
import Synchronization
import Testing
@testable import TrailRuntime

@Suite("Polling observation source", .timeLimit(.minutes(1)))
struct PollingObservationSourceTests {
    @Test("nothing is read until the stream is consumed, and only on demand after that")
    func noLoopWithoutConsumer() async throws {
        let script = ReadScript([1, 2, 3])
        let source = PollingObservationSource(interval: .milliseconds(1)) { script.read() }

        let stream = source.values()
        try await Task.sleep(for: .milliseconds(20))
        #expect(script.reads == 0)

        var values = stream.makeAsyncIterator()
        let first = try await values.next()
        #expect(first == 1)
        try await Task.sleep(for: .milliseconds(20))
        #expect(script.reads == 1)
    }

    @Test("the first element is the current value; later ones only when it changed")
    func emitsOnlyChanges() async throws {
        let script = ReadScript([1, 1, 2, 2, 2, 3])
        let source = PollingObservationSource(interval: .milliseconds(1)) { script.read() }

        var received: [Int] = []
        for try await value in source.values() {
            received.append(value)
            if received.count == 3 { break }
        }

        #expect(received == [1, 2, 3])
        #expect(script.reads == 6)
    }

    @Test("cancelling the consumer ends the loop without an error")
    func cancellationEndsLoop() async throws {
        let script = ReadScript([1])
        let source = PollingObservationSource(interval: .milliseconds(1)) { script.read() }
        let firstValue = AsyncStream<Void>.makeStream()

        let consumer = Task {
            var count = 0
            for try await _ in source.values() {
                count += 1
                firstValue.continuation.yield()
            }
            return count
        }
        for await _ in firstValue.stream { break }
        consumer.cancel()

        #expect(try await consumer.value == 1)
    }

    @Test("a failing read ends the stream with its error")
    func readFailure() async throws {
        let failure = TrailError(code: .deviceNotReady, message: "not booted")
        let source = PollingObservationSource<Int>(interval: .milliseconds(1)) { throw failure }

        await #expect(throws: failure) {
            for try await _ in source.values() {}
        }
    }
}

/// Answers each read with the next scripted value, then repeats the last one.
private final class ReadScript: Sendable {
    private struct State: Sendable {
        var values: [Int]
        var reads = 0
    }

    private let state: Mutex<State>

    init(_ values: [Int]) {
        state = Mutex(State(values: values))
    }

    func read() -> Int {
        state.withLock { state in
            let index = min(state.reads, state.values.count - 1)
            state.reads += 1
            return state.values[index]
        }
    }

    var reads: Int {
        state.withLock { $0.reads }
    }
}
