import Synchronization
import Testing
@testable import TrailIOSSimulator

@Suite("iOS Simulator guest notifications")
struct IOSSimulatorGuestNotifierTests {
    @Test("A guest notification (Shake) is posted in process, never through simctl spawn")
    func postsInProcess() async throws {
        let posted = Mutex<[String]>([])
        let notifier = IOSSimulatorGuestNotifier(udid: "SIM-UDID") { name in
            posted.withLock { $0.append(name) }
        }

        try await notifier.post(IOSSimulatorGuestNotifier.shake)

        #expect(posted.withLock { $0 } == ["com.apple.UIKit.SimulatorShake"])
    }
}
