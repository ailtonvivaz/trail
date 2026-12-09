import Foundation
import Synchronization
import Testing
@testable import TrailIOSDevice
import TrailRuntime
import TrailRuntimeTestSupport

@Suite("IOSDeviceOrientationWatch", .timeLimit(.minutes(1)))
struct IOSDeviceOrientationWatchTests {
    /// The device's answers, and how many reads it got.
    private final class Device: Sendable {
        private let state = Mutex<(answer: DevicePhysicalOrientation, reads: Int)>((.portrait, 0))
        var reads: Int { state.withLock { $0.reads } }

        func hold(_ orientation: DevicePhysicalOrientation) { state.withLock { $0.answer = orientation } }

        func read() -> IOSDeviceOrientationState {
            state.withLock { state in
                state.reads += 1
                let flat = state.answer == .faceUp
                return IOSDeviceOrientationState(
                    orientation: state.answer,
                    nonFlatOrientation: flat ? .landscapeLeft : state.answer,
                    locked: false
                )
            }
        }
    }

    private let device = Device()
    private let clock = FakeRuntimeClock()
    private let interval: UInt64 = 500_000_000

    private func watch() -> IOSDeviceOrientationWatch {
        let device = device
        return IOSDeviceOrientationWatch(deviceID: "udid", clock: clock, interval: .milliseconds(500)) { device.read() }
    }

    @Test("The first geometry read asks the device once")
    func currentReadsOnce() async {
        let watch = watch()
        #expect(await watch.current() == .portrait)
        #expect(await watch.current() == .portrait)
        #expect(device.reads == 1)
    }

    @Test("Nobody observing: nothing is read")
    func noReadsWithoutObservers() async {
        let watch = watch()
        #expect(device.reads == 0)
        watch.finish()
    }

    @Test("A turn by hand signals the observers at the next read")
    func turnByHandSignals() async {
        let watch = watch()
        var changes = watch.changes().makeAsyncIterator()
        await changes.next() // the first reading: where the device already is
        await clock.waitForPendingSleeps(1)

        device.hold(.landscapeRight)
        clock.advance(by: interval)

        await changes.next()
        #expect(await watch.current() == .landscapeRight)
        watch.finish()
    }

    @Test("Lying face up keeps the last upright orientation: no change")
    func faceUpIsNotAChange() async {
        let watch = watch()
        watch.record(.landscapeLeft)
        device.hold(.faceUp)
        var changes = watch.changes().makeAsyncIterator()
        await clock.waitForPendingSleeps(1)
        clock.advance(by: interval)
        await clock.waitForPendingSleeps(1)

        // A turn Trail makes is the next signal: the face-up read between them signalled nothing.
        watch.record(.portrait)
        await changes.next()
        #expect(await watch.current() == .portrait)
        watch.finish()
    }

    @Test("The last observer leaving stops the reads")
    func lastObserverStopsReads() async {
        let watch = watch()
        var changes: AsyncStream<Void>.Iterator? = watch.changes().makeAsyncIterator()
        await changes?.next()
        await clock.waitForPendingSleeps(1)
        changes = nil
        await clock.waitForPendingSleeps(0)
        let reads = device.reads
        clock.advance(by: interval * 4)
        #expect(device.reads == reads)
        watch.finish()
    }
}
