import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient device fold mapping")
struct TrailClientDeviceFoldMappingTests {
    @Test("Screen display maps and rejects a posture without a second panel")
    func screenDisplay() throws {
        let display = try GeneratedModelMapper.screenDisplay(.init(
            identifier: 3,
            panelCount: 2,
            posture: .unfolded,
            nativePixelSize: .init(width: 2006, height: 2852),
            contentRotation: 1
        ))
        #expect(display.isFoldable)
        #expect(display.posture == .unfolded)
        for invalid: Components.Schemas.ScreenDisplay in [
            .init(identifier: 1, panelCount: 1, posture: .folded,
                  nativePixelSize: .init(width: 1, height: 1), contentRotation: 0),
            .init(identifier: 3, panelCount: 2, posture: nil,
                  nativePixelSize: .init(width: 1, height: 1), contentRotation: 0),
            .init(identifier: 3, panelCount: 2, posture: .folded,
                  nativePixelSize: .init(width: 1, height: 1), contentRotation: 5),
        ] {
            #expect(throws: TrailClientError.self) {
                try GeneratedModelMapper.screenDisplay(invalid)
            }
        }
    }

    @Test("Fold receipts keep a missing hinge reading as nil and map pose and orientation")
    func foldChange() throws {
        let result = try GeneratedModelMapper.deviceFoldChange(.init(
            deviceId: "ios-simulator:duo",
            sessionId: "session-1",
            generation: 1,
            sequence: 2,
            before: .init(
                posture: .folded, hingeAngleDegrees: nil, displayIdentifier: 1, panelCount: 2,
                supportedPoses: [.closed, .tent, .laptop, .book, .open]
            ),
            after: .init(
                posture: .unfolded, hingeAngleDegrees: 180, displayIdentifier: 3, panelCount: 2,
                orientation: .landscapeLeft, pose: .open, supportedPoses: [.closed, .laptop, .book, .open]
            ),
            durationMilliseconds: 1_500,
            metadata: .init(
                protocolVersion: .init(major: 0, minor: 1),
                correlationId: "corr-1"
            )
        ))
        #expect(result.before.hingeAngleDegrees == nil)
        #expect(result.before.pose == nil)
        #expect(result.before.orientation == nil)
        #expect(result.after.posture == .unfolded)
        #expect(result.after.pose == .open)
        #expect(result.after.orientation == .landscapeLeft)
        #expect(result.before.supportedPoses == DevicePose.allCases)
        #expect(result.after.supportedPoses == [.closed, .laptop, .book, .open])
    }

    @Test("Every wire pose maps both ways")
    func poses() {
        for pose in DevicePose.allCases {
            #expect(GeneratedModelMapper.devicePose(GeneratedModelMapper.devicePose(pose)) == pose)
            #expect(GeneratedModelMapper.devicePose(pose).rawValue == pose.rawValue)
        }
    }
}
