import Testing
@testable import TrailDaemon
import TrailRuntime

@Suite("Daemon device state board")
struct DaemonDeviceStateBoardTests {
    @Test("a subscriber gets the latest state first, then each change of its device only")
    func latestThenChanges() async throws {
        let board = DaemonDeviceStateBoard<Int>()
        let one = try Self.device("one")
        let two = try Self.device("two")
        board.publish(1, for: one)

        var changes = board.changes(for: one).makeAsyncIterator()
        let first = await changes.next()
        #expect(first == 1)

        board.publish(7, for: two)
        board.publish(2, for: one)
        let second = await changes.next()
        #expect(second == 2)
        #expect(board.latest(for: two) == 7)
    }

    @Test("an unchanged publish is dropped and a device never published has no state")
    func dropsUnchanged() async throws {
        let board = DaemonDeviceStateBoard<Int>()
        let device = try Self.device("unchanged")
        #expect(board.latest(for: device) == nil)

        var changes = board.changes(for: device).makeAsyncIterator()
        board.publish(3, for: device)
        let first = await changes.next()
        #expect(first == 3)
        board.publish(3, for: device)
        board.publish(4, for: device)
        let next = await changes.next()
        #expect(next == 4)
    }

    @Test("a slow subscriber keeps only the newest state and a dropped stream unsubscribes")
    func latestOnlyAndUnsubscribe() async throws {
        let board = DaemonDeviceStateBoard<Int>()
        let device = try Self.device("slow")
        do {
            var changes = board.changes(for: device).makeAsyncIterator()
            #expect(board.subscriberCount == 1)
            board.publish(1, for: device)
            board.publish(2, for: device)
            board.publish(3, for: device)
            let newest = await changes.next()
            #expect(newest == 3)
        }
        for _ in 0 ..< 100 where board.subscriberCount != 0 { await Task.yield() }
        #expect(board.subscriberCount == 0)
    }

    private static func device(_ suffix: String) throws -> DeviceID {
        try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "board-\(suffix)")
    }
}
