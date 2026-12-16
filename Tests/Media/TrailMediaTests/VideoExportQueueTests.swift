import Synchronization
import Testing
@testable import TrailMedia

/// A few exports run at once and the others wait their turn.
@Suite("Video export queue", .timeLimit(.minutes(1)))
struct VideoExportQueueTests {
    @Test("never more than the limit at once, and every one runs")
    func limit() async throws {
        let slots = VideoExportSlots(2)
        let running = Mutex((now: 0, most: 0))
        let done = try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 0..<12 {
                group.addTask {
                    try await VideoExportQueue.run(in: slots) {
                        running.withLock { $0.now += 1; $0.most = max($0.most, $0.now) }
                        await Task.yield()
                        running.withLock { $0.now -= 1 }
                        return index
                    }
                }
            }
            return try await group.reduce(into: Set<Int>()) { $0.insert($1) }
        }
        #expect(done == Set(0..<12))
        #expect(running.withLock { $0.most } <= 2)
    }

    @Test("one cancelled in the line leaves it without running, and the next gets its turn")
    func cancelledWhileWaiting() async throws {
        let slots = VideoExportSlots(1)
        try await slots.take()
        let ran = Mutex<[String]>([])
        let cancelled = Task { try await VideoExportQueue.run(in: slots) { ran.withLock { $0.append("cancelled") } } }
        while slots.waiting < 1 { await Task.yield() }
        let next = Task { try await VideoExportQueue.run(in: slots) { ran.withLock { $0.append("next") } } }
        while slots.waiting < 2 { await Task.yield() }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        slots.give()
        try await next.value
        #expect(ran.withLock { $0 } == ["next"])
    }

    @Test("an export that fails gives its turn back")
    func failureGivesTurnBack() async throws {
        struct Failure: Error {}
        let slots = VideoExportSlots(1)
        await #expect(throws: Failure.self) { try await VideoExportQueue.run(in: slots) { throw Failure() } }
        #expect(try await VideoExportQueue.run(in: slots) { 1 } == 1)
    }
}
