import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

/// Drives a booted foldable through every pose from the host. Opt-in and WRITING (hinge and
/// orientation): `TRAIL_LIVE_FOLD_UDID=<udid> swift test --filter HostFoldLive`. Run it only on a
/// simulator no daemon or Runner is driving.
private let liveFoldUDID = ProcessInfo.processInfo.environment["TRAIL_LIVE_FOLD_UDID"]

@Suite("Host fold live (writes hinge and orientation)", .enabled(if: liveFoldUDID != nil), .serialized)
struct HostFoldLiveTests {
    @Test("Every pose lights its panel and is read back as that pose")
    func everyPose() async throws {
        let controller = IOSHostFoldController(
            hardware: try IOSCoreDeviceFoldHardware.live(udid: try #require(liveFoldUDID))
        )
        let clock = ContinuousClock()
        let initial = try await controller.state()
        print("initial posture=\(initial.posture) angle=\(initial.hingeAngleDegrees.map { String($0) } ?? "-")")
        // Down from open first, so `tent` exercises the pass through the closed fold.
        for pose in [DevicePose.open, .tent, .laptop, .book, .closed] {
            var reached: DeviceFoldState?
            let elapsed = try await clock.measure {
                reached = try await controller.change(DeviceFoldChangeRequest(target: .pose(pose)))
            }
            let state = try #require(reached)
            print(
                "pose=\(pose) posture=\(state.posture) display=\(state.displayIdentifier) angle=\(state.hingeAngleDegrees.map { String($0) } ?? "-") read=\(state.pose.map(\.rawValue) ?? "-") elapsed=\(elapsed)"
            )
            #expect(state.pose == pose)
            #expect(try await controller.state().pose == pose)
        }
        await controller.close()
    }
}
