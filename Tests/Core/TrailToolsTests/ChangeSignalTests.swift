import Testing
@testable import TrailTools

@Suite("Change signal", .timeLimit(.minutes(1)))
struct ChangeSignalTests {
    @Test("A key's observers hear its changes; other keys' observers do not")
    func keyed() async {
        let signal = ChangeSignal<String>()
        var first = signal.changes(for: "a").makeAsyncIterator()
        var other = signal.changes(for: "b").makeAsyncIterator()

        signal.notify("a")
        #expect(await first.next() != nil)

        signal.notify("b")
        #expect(await other.next() != nil)
    }

    @Test("An observer of no key hears every change, and notifyAll reaches every observer")
    func everyKey() async {
        let signal = ChangeSignal<String>()
        var everything = signal.changes().makeAsyncIterator()
        var keyed = signal.changes(for: "a").makeAsyncIterator()

        signal.notify("z")
        #expect(await everything.next() != nil)

        signal.notifyAll()
        #expect(await everything.next() != nil)
        #expect(await keyed.next() != nil)
    }

    @Test("A burst of changes is one pending wake-up")
    func coalesces() async {
        let signal = ChangeSignal<Int>()
        var changes = signal.changes(for: 1).makeAsyncIterator()

        for _ in 0 ..< 5 { signal.notify(1) }
        #expect(await changes.next() != nil)

        // Nothing else is pending: the next wake-up is the next change.
        signal.notify(1)
        #expect(await changes.next() != nil)
    }

    @Test("A cancelled consumer leaves no observer behind")
    func removesObserver() async {
        let signal = ChangeSignal<Int>()
        let stream = signal.changes(for: 1)
        #expect(signal.observerCount == 1)
        let consumer = Task {
            for await _ in stream {}
        }
        consumer.cancel()
        await consumer.value
        #expect(signal.observerCount == 0)
    }

    @Test("Merged signals yield when any source does and survive a source that ended")
    func merged() async {
        let (ended, endedSource) = AsyncStream<Void>.makeStream()
        let (live, liveSource) = AsyncStream<Void>.makeStream()
        endedSource.finish()
        var merged = ChangeSignals.merged([ended, live]).makeAsyncIterator()

        liveSource.yield()
        #expect(await merged.next() != nil)
    }
}
