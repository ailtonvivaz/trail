import CoreGraphics
import Testing
import TrailClient
import TrailMedia
import TrailMirror
@testable import TrailAppUI

/// Turning a physical Android device from Trail turns the DEVICE: an app that
/// keeps its orientation never redraws, and the device still shows turned, with the picture as
/// the app drew it lying inside and the touch landing where the app drew.
struct PhysicalAndroidHoldTests {
    private func locked(_ surfaceRotation: Int, byTrail: Bool = true) -> DeviceRotationLockState {
        DeviceRotationLockState(automatic: false, changedByTrail: byTrail, lockedTurns: surfaceRotation)
    }

    private let automatic = DeviceRotationLockState(automatic: true, changedByTrail: false, lockedTurns: nil)

    @Test func askedTurnShowsAtOnce() {
        #expect(PhysicalAndroidHold.heldTurns(asked: 3, lock: automatic, contentTurns: 0) == 3)
    }

    @Test func portraitOnlyAppKeepsTheDeviceTurned() {
        // Locked at ROTATION_90 (top turned left = 3 clockwise quarter turns on screen); the app
        // keeps portrait, so the interface never leaves 0. The asked turn is long settled.
        #expect(PhysicalAndroidHold.heldTurns(asked: nil, lock: locked(1), contentTurns: 0) == 3)
        #expect(PhysicalAndroidHold.heldTurns(asked: nil, lock: locked(3), contentTurns: 0) == 1)
        #expect(PhysicalAndroidHold.heldTurns(asked: nil, lock: locked(2), contentTurns: 0) == 2)
    }

    @Test func lockAnswersTheAskedTurnWithoutARedraw() {
        #expect(PhysicalAndroidHold.answers(asked: 3, lock: locked(1), contentTurns: 0))
        #expect(!PhysicalAndroidHold.answers(asked: 3, lock: locked(0), contentTurns: 0))
        #expect(!PhysicalAndroidHold.answers(asked: 3, lock: automatic, contentTurns: 0))
        // An unread lock: the redraw alone answers.
        #expect(PhysicalAndroidHold.answers(asked: 3, lock: nil, contentTurns: 3))
    }

    @Test func sensorFollowsHowTheDeviceIsHeldOverTheInterface() {
        // A portrait-only app on a device turned by hand: the device turns, the picture does not.
        #expect(PhysicalAndroidHold.heldTurns(asked: nil, lock: automatic, contentTurns: 0, physicalTurns: 1) == 1)
        #expect(PhysicalAndroidHold.turns(held: "landscapeLeft") == 3)
        #expect(PhysicalAndroidHold.turns(held: "faceUp") == nil)
    }

    @Test func sensorOrUnreadLockFollowsTheInterface() {
        #expect(PhysicalAndroidHold.heldTurns(asked: nil, lock: automatic, contentTurns: 3) == 3)
        #expect(PhysicalAndroidHold.heldTurns(asked: nil, lock: nil, contentTurns: 1) == 1)
        #expect(PhysicalAndroidHold.heldTurns(asked: nil, lock: nil, contentTurns: nil) == nil)
    }

    @Test func surfaceRotationTurnsTheOtherWayOnScreen() {
        #expect((0 ... 3).map(PhysicalAndroidHold.turns(lockedAt:)) == [0, 3, 2, 1])
    }

    /// The picture of an app that never redraws stays as drawn inside the turned mirror: laid out
    /// as the panel at rest, not turned, not refitted; `HeldDeviceView` turns the whole mirror.
    @Test func pictureOfAnAppThatNeverRedrawsStaysAsDrawn() throws {
        let stream = MirrorStreamGeometry(width: 720, height: 1_600, contentRotation: ScreenContentRotation.none)
        let rotation = ScreenOrientationReconciler.pictureRotation(
            stream: stream,
            screen: nil,
            shellTurns: 0,
            isAndroid: true
        )
        #expect(rotation == .none)

        // The mirror's own (unturned) space is the panel at rest whatever the hold: a touch maps
        // straight to the screen as the app drew it.
        let transform = try #require(ScreenCoordinateTransform(
            sourceSize: CGSize(width: 720, height: 1_600),
            viewportSize: CGSize(width: 360, height: 800),
            rotation: rotation
        ))
        #expect(transform.fittedRect == CGRect(x: 0, y: 0, width: 360, height: 800))
        let point = try #require(transform.normalizedDevicePoint(fromViewPoint: CGPoint(x: 90, y: 600)))
        #expect(abs(point.x - 0.25) < 1e-9)
        #expect(abs(point.y - 0.75) < 1e-9)
    }

    /// Once another app does redraw for the lock, its picture is turned back by its own turn and
    /// stands upright in the turned mirror; the touch follows the same turn.
    @Test func pictureDrawnForTheLockStandsUpright() throws {
        let stream = MirrorStreamGeometry(width: 1_600, height: 720, contentRotation: .counterClockwise90)
        let rotation = ScreenOrientationReconciler.pictureRotation(
            stream: stream,
            screen: nil,
            shellTurns: 0,
            isAndroid: true
        )
        #expect(rotation == .clockwise90)
        let transform = try #require(ScreenCoordinateTransform(
            sourceSize: CGSize(width: 1_600, height: 720),
            viewportSize: CGSize(width: 360, height: 800),
            rotation: rotation
        ))
        // The landscape picture's top-left corner sits at the panel's top-right.
        let corner = transform.viewPoint(fromNormalizedDevicePoint: .zero)
        #expect(abs(corner.x - 360) < 1e-9)
        #expect(abs(corner.y) < 1e-9)
    }
}
