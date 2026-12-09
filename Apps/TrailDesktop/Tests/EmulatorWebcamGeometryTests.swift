import CoreGraphics
import Testing
@testable import TrailDesktop

@Suite("Emulator webcam geometry")
struct EmulatorWebcamGeometryTests {
    private let emulatorFrame = DesktopCameraFrameGeometry(
        width: 640,
        height: 480,
        safeArea: DesktopCameraFrameRect(x: 0, y: 0, width: 360, height: 480),
        source: .platformDictated
    )

    @Test("A 16:9 Mac camera loses its sides to the 4:3 frame")
    func wideCamera() {
        let region = EmulatorWebcamGeometry.frameRegion(
            source: CGSize(width: 1920, height: 1080),
            frame: emulatorFrame
        )
        #expect(abs(region.minX - 0.125) < 0.0001)
        #expect(abs(region.width - 0.75) < 0.0001)
        #expect(region.minY == 0)
        #expect(region.height == 1)
    }

    @Test("A 4:3 Mac camera is first cut to 16:9, then to the frame")
    func standardCamera() {
        let region = EmulatorWebcamGeometry.frameRegion(
            source: CGSize(width: 1280, height: 960),
            frame: emulatorFrame
        )
        #expect(abs(region.minX - 0.125) < 0.0001)
        #expect(abs(region.width - 0.75) < 0.0001)
        #expect(abs(region.minY - 0.125) < 0.0001)
        #expect(abs(region.height - 0.75) < 0.0001)
    }

    @Test("The region keeps the shape of the whole frame (the sensor), not of its safe area")
    func regionAspectMatchesTheCard() {
        let source = CGSize(width: 1920, height: 1080)
        let region = EmulatorWebcamGeometry.frameRegion(source: source, frame: emulatorFrame)
        let aspect = (region.width * source.width) / (region.height * source.height)
        #expect(abs(aspect - emulatorFrame.aspectRatio) < 0.001)
        #expect(abs(emulatorFrame.aspectRatio - 4.0 / 3.0) < 0.0001)
    }
}

/// The iOS Simulator frame: a 3:4 sensor whose middle, screen-shaped part is what a full-screen
/// preview shows (iPhone 18 Pro: 1967 × 2622 with the safe area 380,0,1206 × 2622).
@Suite("Composed camera frame geometry")
struct ComposedCameraFrameGeometryTests {
    private let frame = DesktopCameraFrameGeometry(
        width: 1967,
        height: 2622,
        safeArea: DesktopCameraFrameRect(x: 380, y: 0, width: 1206, height: 2622),
        source: .platformDictated
    )

    @Test("The card takes the sensor's shape")
    func sensorAspect() {
        #expect(abs(frame.aspectRatio - 1967.0 / 2622.0) < 0.0001)
    }

    @Test("Cover fills the full sensor height and reaches past it on the sides, centered")
    func coverLandscapeWebcam() {
        let region = frame.contentRegion(source: CGSize(width: 1920, height: 1080), fit: .cover)
        #expect(abs(region.minY) < 0.0001)
        #expect(abs(region.height - 1) < 0.0001)
        let drawWidth = 1920.0 * 2622.0 / 1080.0
        #expect(abs(region.width - drawWidth / 1967.0) < 0.0001)
        #expect(abs(region.midX - 0.5) < 0.0001)
    }

    @Test("Contain touches the full sensor width, letterboxed top and bottom only")
    func containLandscapeWebcam() {
        let region = frame.contentRegion(source: CGSize(width: 1920, height: 1080), fit: .contain)
        #expect(abs(region.minX) < 0.0001)
        #expect(abs(region.width - 1) < 0.0001)
        let drawHeight = 1080.0 * 1967.0 / 1920.0
        #expect(abs(region.height - drawHeight / 2622.0) < 0.0001)
        #expect(abs(region.midY - 0.5) < 0.0001)
    }

    @Test("The visible part, normalized")
    func normalizedVisible() {
        let rect = frame.normalizedVisibleRect
        #expect(abs(rect.minX - 380.0 / 1967.0) < 0.0001)
        #expect(abs(rect.width - 1206.0 / 1967.0) < 0.0001)
        #expect(rect.minY == 0)
        #expect(rect.height == 1)
    }
}
