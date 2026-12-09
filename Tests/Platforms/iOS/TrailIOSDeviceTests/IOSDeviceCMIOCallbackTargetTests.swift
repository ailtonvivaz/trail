#if os(macOS)
import Dispatch
import Foundation
import Synchronization
import Testing
@testable import TrailIOSDevice

@Suite("CMIO callback target", .timeLimit(.minutes(1)))
struct IOSDeviceCMIOCallbackTargetTests {
    @Test("a signal runs the handler on the drain queue, not on the signalling thread")
    func signalRunsHandlerOnQueue() async {
        let queue = DispatchQueue(label: "test.cmio.target.drain")
        let target = IOSDeviceCMIOCallbackTarget()
        let ran = Mutex(0)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = Mutex(false)
            target.arm(queue: queue) {
                dispatchPrecondition(condition: .onQueue(queue))
                ran.withLock { $0 += 1 }
                let first = resumed.withLock { flag -> Bool in
                    defer { flag = true }
                    return !flag
                }
                if first { continuation.resume() }
            }
        }
        target.signal()
        queue.sync {}
        target.disarm()
        #expect(ran.withLock { $0 } >= 1)
    }

    @Test("after disarm no signal reaches the handler")
    func disarmSilencesSignals() {
        let queue = DispatchQueue(label: "test.cmio.target.disarm")
        let target = IOSDeviceCMIOCallbackTarget()
        let ran = Mutex(0)
        target.arm(queue: queue) { ran.withLock { $0 += 1 } }
        target.disarm()
        queue.sync {}
        let baseline = ran.withLock { $0 }
        for _ in 0..<1_000 { target.signal() }
        queue.sync {}
        #expect(ran.withLock { $0 } == baseline)
    }

    @Test("signals from many threads while disarming and re-arming never crash and coalesce")
    func concurrentSignalAndDisarm() {
        let queue = DispatchQueue(label: "test.cmio.target.race")
        let target = IOSDeviceCMIOCallbackTarget()
        let ran = Mutex(0)
        target.arm(queue: queue) { ran.withLock { $0 += 1 } }
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for index in 0..<5_000 {
                target.signal()
                if worker == 0, index % 500 == 0 {
                    target.arm(queue: queue) { ran.withLock { $0 += 1 } }
                }
            }
        }
        target.disarm()
        queue.sync {}
        #expect(ran.withLock { $0 } < 8 * 5_000)
    }
}
#endif
