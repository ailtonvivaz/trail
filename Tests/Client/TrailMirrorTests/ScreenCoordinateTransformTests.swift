import CoreGraphics
import Testing
@testable import TrailMirror
import TrailMedia

@Suite("Screen coordinate transform")
struct ScreenCoordinateTransformTests {
    @Test("A wide picture in a device held on its side takes touches where they land once the device has turned")
    func bareScreenTurnedOnItsSide() throws {
        let wide = MirrorStreamGeometry(width: 800, height: 400)
        #expect(ScreenOrientationReconciler.bareScreenRotation(stream: MirrorStreamGeometry(width: 400, height: 800)) == .none)
        let transform = try #require(ScreenCoordinateTransform(
            sourceSize: wide.size,
            viewportSize: CGSize(width: 400, height: 800),
            rotation: ScreenOrientationReconciler.bareScreenRotation(stream: wide)
        ))
        // The device turns a quarter clockwise: its bottom-left corner becomes the picture's top-left.
        let corner = transform.viewPoint(fromNormalizedDevicePoint: .zero)
        #expect(abs(corner.x) < 1e-9)
        #expect(abs(corner.y - 800) < 1e-9)
    }

    @Test("Aspect fit preserves phone ratio and centers letterbox")
    func aspectFitLetterbox() throws {
        let transform = try #require(ScreenCoordinateTransform(
            sourceSize: CGSize(width: 1_000, height: 2_000),
            viewportSize: CGSize(width: 1_000, height: 1_000)
        ))

        #expect(transform.fittedRect == CGRect(x: 250, y: 0, width: 500, height: 1_000))
        #expect(transform.normalizedDevicePoint(fromViewPoint: CGPoint(x: 249, y: 500)) == nil)
        #expect(transform.normalizedDevicePoint(fromViewPoint: CGPoint(x: 500, y: 500)) == CGPoint(x: 0.5, y: 0.5))
    }

    @Test("Each rotation round-trips normalized points")
    func rotationsRoundTrip() throws {
        let source = CGPoint(x: 0.2, y: 0.7)
        for rotation in [
            ScreenContentRotation.none,
            .clockwise90,
            .clockwise180,
            .counterClockwise90,
        ] {
            let transform = try #require(ScreenCoordinateTransform(
                sourceSize: CGSize(width: 300, height: 600),
                viewportSize: CGSize(width: 900, height: 700),
                rotation: rotation
            ))
            let mapped = transform.viewPoint(fromNormalizedDevicePoint: source)
            let roundTrip = try #require(transform.normalizedDevicePoint(fromViewPoint: mapped))
            #expect(abs(roundTrip.x - source.x) < 0.000_001)
            #expect(abs(roundTrip.y - source.y) < 0.000_001)
        }
    }

    @Test("Perception screen frames share the mirror transform")
    func perceptionFrameMapping() throws {
        let geometry = MirrorScreenGeometry(
            viewportX: 10,
            viewportY: 20,
            viewportWidth: 200,
            viewportHeight: 400,
            pixelWidth: 400,
            pixelHeight: 800,
            scale: 2,
            orientation: "portrait",
            physicalOrientation: "portrait"
        )
        let transform = try #require(ScreenCoordinateTransform(
            sourceSize: geometry.pixelSize,
            viewportSize: CGSize(width: 500, height: 1_000)
        ))
        let normalized = try #require(transform.normalizedDeviceRect(
            fromScreenPointRect: CGRect(x: 30, y: 60, width: 40, height: 80),
            screenGeometry: geometry
        ))

        #expect(normalized == CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        let viewRect = transform.viewRect(fromNormalizedDeviceRect: normalized)
        #expect(abs(viewRect.minX - 50) < 0.000_001)
        #expect(abs(viewRect.minY - 100) < 0.000_001)
        #expect(abs(viewRect.width - 100) < 0.000_001)
        #expect(abs(viewRect.height - 200) < 0.000_001)
    }

    @Test("A clockwise turn puts the picture's left edge on top, as the video layer draws it")
    func clockwiseTurnDirection() throws {
        // Held in portrait, an interface at ROTATION_90 draws the panel's top (its camera) on the
        // upright picture's left edge; turned clockwise into the portrait shell it is on top again.
        let transform = try #require(ScreenCoordinateTransform(
            sourceSize: CGSize(width: 800, height: 400),
            viewportSize: CGSize(width: 400, height: 800),
            rotation: .clockwise90
        ))
        let camera = transform.viewPoint(fromNormalizedDevicePoint: CGPoint(x: 0, y: 0.5))
        #expect(abs(camera.x - 200) < 0.000_001)
        #expect(abs(camera.y) < 0.000_001)
    }

    @Test("Orientation reconciliation handles stream axis changes")
    func orientationReconciliation() {
        let geometry = MirrorScreenGeometry(
            viewportX: 0,
            viewportY: 0,
            viewportWidth: 400,
            viewportHeight: 200,
            pixelWidth: 800,
            pixelHeight: 400,
            scale: 2,
            orientation: "landscape",
            physicalOrientation: "landscapeLeft"
        )

        #expect(ScreenOrientationReconciler.rotation(
            stream: MirrorStreamGeometry(width: 400, height: 800),
            screen: geometry
        ) == .counterClockwise90)

        // The interface's own turn wins: an app that keeps landscape-right stays sideways on a
        // device turned upside down.
        var keptLandscape = MirrorScreenGeometry(
            viewportX: 0,
            viewportY: 0,
            viewportWidth: 400,
            viewportHeight: 200,
            pixelWidth: 800,
            pixelHeight: 400,
            scale: 2,
            orientation: "landscape",
            physicalOrientation: "portraitUpsideDown"
        )
        keptLandscape.contentRotation = .clockwise90
        #expect(ScreenOrientationReconciler.rotation(
            stream: MirrorStreamGeometry(width: 400, height: 800),
            screen: keptLandscape
        ) == .clockwise90)
        // Streamed upright already (the daemon turned it): no turn on top.
        #expect(ScreenOrientationReconciler.rotation(
            stream: MirrorStreamGeometry(width: 800, height: 400),
            screen: keptLandscape
        ) == .none)

        // A single display held upside down over a portrait interface turns whole, shell and
        // screen (`HeldDeviceView`): the picture is not turned on its own.
        let upsideDown = MirrorScreenGeometry(
            viewportX: 0,
            viewportY: 0,
            viewportWidth: 200,
            viewportHeight: 400,
            pixelWidth: 400,
            pixelHeight: 800,
            scale: 2,
            orientation: "portrait",
            physicalOrientation: "portraitUpsideDown"
        )
        #expect(ScreenOrientationReconciler.rotation(
            stream: MirrorStreamGeometry(width: 400, height: 800),
            screen: upsideDown
        ) == .none)
    }

    @Test("Under an upside-down iOS interface the frame is the native buffer: touches turn back to upright")
    func halfTurnedFrame() throws {
        var screen = MirrorScreenGeometry(
            viewportX: 0,
            viewportY: 0,
            viewportWidth: 372,
            viewportHeight: 566,
            pixelWidth: 744,
            pixelHeight: 1_133,
            scale: 2,
            orientation: "portraitUpsideDown",
            physicalOrientation: "portraitUpsideDown"
        )
        screen.contentRotation = .clockwise180
        let stream = MirrorStreamGeometry(width: 744, height: 1_133, contentRotation: .clockwise180)
        #expect(ScreenOrientationReconciler.frameIsHalfTurned(stream: stream, screen: screen, isAndroid: false))
        #expect(!ScreenOrientationReconciler.frameIsHalfTurned(stream: stream, screen: screen, isAndroid: true))
        let quarter = MirrorStreamGeometry(width: 1_133, height: 744, contentRotation: .clockwise90)
        #expect(!ScreenOrientationReconciler.frameIsHalfTurned(stream: quarter, screen: screen, isAndroid: false))

        // The picture is turned half way to read upright, so the top left of the view is the
        // frame's bottom right, and the upright screen's top left again.
        let transform = try #require(ScreenCoordinateTransform(
            sourceSize: CGSize(width: 744, height: 1_133),
            viewportSize: CGSize(width: 744, height: 1_133),
            rotation: .clockwise180,
            frameIsHalfTurned: true
        ))
        let device = try #require(transform.normalizedDevicePoint(fromViewPoint: CGPoint(x: 74.4, y: 113.3)))
        #expect(abs(device.x - 0.1) < 0.001 && abs(device.y - 0.1) < 0.001)
        let view = transform.viewPoint(fromNormalizedDevicePoint: CGPoint(x: 0.1, y: 0.1))
        #expect(abs(view.x - 74.4) < 0.01 && abs(view.y - 113.3) < 0.01)
    }

    /// android-mirror-rotation: the turn belongs to the frames on screen. The screen geometry
    /// is read apart from the stream and lands before or after a turn's first frame; read from it,
    /// a portrait frame was turned as landscape (squeezed strip on black) for a frame or two.
    @Test("An Android picture turns by the stream's declared turn, not the screen read")
    func androidPictureTurnFollowsStream() {
        let portraitRead = Self.androidScreen(width: 1_080, height: 2_400, turn: .none)
        let landscapeRead = Self.androidScreen(width: 2_400, height: 1_080, turn: .counterClockwise90)

        // New landscape frames (ROTATION_90 → 3) while the read still says portrait.
        let landscapeFrames = MirrorStreamGeometry(width: 1_600, height: 720, contentRotation: .counterClockwise90)
        #expect(ScreenOrientationReconciler.pictureRotation(
            stream: landscapeFrames, screen: portraitRead, shellTurns: 0, isAndroid: true
        ) == .clockwise90)
        // Old portrait frames still on screen while the read already says landscape.
        let portraitFrames = MirrorStreamGeometry(width: 720, height: 1_600, contentRotation: ScreenContentRotation.none)
        #expect(ScreenOrientationReconciler.pictureRotation(
            stream: portraitFrames, screen: landscapeRead, shellTurns: 0, isAndroid: true
        ) == .none)
        // A stream that opens turned, before any screen read.
        #expect(ScreenOrientationReconciler.pictureRotation(
            stream: landscapeFrames, screen: nil, shellTurns: 0, isAndroid: true
        ) == .clockwise90)
        // A foldable's shell already tells before any screen read: never the single panel's turn.
        #expect(ScreenOrientationReconciler.pictureRotation(
            stream: landscapeFrames, screen: nil, shellTurns: 0, isAndroid: true, isFoldable: true
        ) == .none)
        // A daemon before 1.82 declares nothing: the screen read is all there is.
        #expect(ScreenOrientationReconciler.pictureRotation(
            stream: MirrorStreamGeometry(width: 1_600, height: 720),
            screen: landscapeRead, shellTurns: 0, isAndroid: true
        ) == .clockwise90)
    }

    @Test("A new epoch's geometry waits for its first frame only over a picture of another epoch")
    func geometryWaitsForItsFrame() {
        let current = MirrorStreamGeometry(width: 720, height: 1_600)
        #expect(MirrorStreamSession.holdsGeometryUntilFrame(
            current: current, hasPresentedFrame: true, currentEpoch: 1, incomingEpoch: 2
        ))
        // Same epoch: nothing to wait for.
        #expect(!MirrorStreamSession.holdsGeometryUntilFrame(
            current: current, hasPresentedFrame: true, currentEpoch: 2, incomingEpoch: 2
        ))
        // Opening or after a flush: the display target needs the geometry to exist at all.
        #expect(!MirrorStreamSession.holdsGeometryUntilFrame(
            current: nil, hasPresentedFrame: false, currentEpoch: nil, incomingEpoch: 1
        ))
        #expect(!MirrorStreamSession.holdsGeometryUntilFrame(
            current: current, hasPresentedFrame: false, currentEpoch: 1, incomingEpoch: 2
        ))
    }

    private static func androidScreen(width: Int, height: Int, turn: ScreenContentRotation) -> MirrorScreenGeometry {
        var geometry = MirrorScreenGeometry(
            viewportX: 0,
            viewportY: 0,
            viewportWidth: Double(width) / 2.625,
            viewportHeight: Double(height) / 2.625,
            pixelWidth: width,
            pixelHeight: height,
            scale: 2.625,
            orientation: width > height ? "landscape" : "portrait",
            physicalOrientation: "portrait"
        )
        geometry.contentRotation = turn
        return geometry
    }
}
