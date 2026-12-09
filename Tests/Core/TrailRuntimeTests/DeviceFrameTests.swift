import Foundation
import Testing
@testable import TrailRuntime

@Suite("Device frame contract")
struct DeviceFrameTests {
    @Test("Physical frame layers are provider-neutral and content addressed")
    func providerNeutralLayers() throws {
        let frameSize = try ScreenPixelSize(width: 872, height: 1_816)
        let displayRect = try ScreenRect(x: 34, y: 34, width: 804, height: 1_748)
        let data = Data([0x89, 0x50, 0x4E, 0x47])
        let overlay = try DeviceFrameLayer(
            role: .shellOverlay,
            pixelSize: frameSize,
            destinationRect: try ScreenRect(x: 0, y: 0, width: 872, height: 1_816),
            contentType: "image/png",
            data: data
        )
        let frame = try PlatformDeviceFrame(
            screenGeometry: screenGeometry(width: 402, height: 874),
            frameSize: frameSize,
            displayRect: displayRect,
            cornerRadii: radii(92),
            sourceRevision: "devicekit-phone11-portrait",
            layers: [overlay]
        )

        #expect(frame.layers.map(\.role) == [.shellOverlay])
        #expect(overlay.sha256.count == 64)
        #expect(frame.displayRect == displayRect)
    }

    @Test("An AVD mask declares that alpha represents physical occlusion")
    func androidOcclusionMask() throws {
        let frameSize = try ScreenPixelSize(width: 1_527, height: 3_289)
        let displayRect = try ScreenRect(x: 41, y: 72, width: 1_440, height: 3_120)
        let fullFrame = try ScreenRect(x: 0, y: 0, width: 1_527, height: 3_289)
        let background = try DeviceFrameLayer(
            role: .shellUnderlay,
            pixelSize: frameSize,
            destinationRect: fullFrame,
            contentType: "image/webp",
            data: Data([0x52, 0x49, 0x46, 0x46])
        )
        let maskSize = try ScreenPixelSize(width: 1_440, height: 3_120)
        let mask = try DeviceFrameLayer(
            role: .displayMask,
            maskPolarity: .occludedAlpha,
            pixelSize: maskSize,
            destinationRect: displayRect,
            contentType: "image/webp",
            data: Data([0x52, 0x49, 0x46, 0x46, 0x01])
        )

        let frame = try PlatformDeviceFrame(
            screenGeometry: screenGeometry(width: 1_440, height: 3_120),
            frameSize: frameSize,
            displayRect: displayRect,
            cornerRadii: radii(96),
            sourceRevision: "avd-pixel-6-pro-portrait",
            layers: [background, mask]
        )

        #expect(frame.layers.map(\.role) == [.shellUnderlay, .displayMask])
        #expect(frame.layers.last?.maskPolarity == .occludedAlpha)
    }

    @Test("Frame rejects a display outside the artwork")
    func rejectsOutOfBoundsDisplay() throws {
        let frameSize = try ScreenPixelSize(width: 100, height: 200)
        let layer = try DeviceFrameLayer(
            role: .shellOverlay,
            pixelSize: frameSize,
            destinationRect: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            contentType: "image/png",
            data: Data([1])
        )

        #expect(throws: TrailError.self) {
            _ = try PlatformDeviceFrame(
                screenGeometry: screenGeometry(width: 90, height: 180),
                frameSize: frameSize,
                displayRect: ScreenRect(x: 10, y: 10, width: 100, height: 180),
                cornerRadii: radii(0),
                sourceRevision: "invalid",
                layers: [layer]
            )
        }
    }

    @Test("Only mask layers may declare alpha polarity")
    func rejectsPolarityOnShell() throws {
        #expect(throws: TrailError.self) {
            _ = try DeviceFrameLayer(
                role: .shellUnderlay,
                maskPolarity: .occludedAlpha,
                pixelSize: ScreenPixelSize(width: 10, height: 10),
                destinationRect: ScreenRect(x: 0, y: 0, width: 10, height: 10),
                contentType: "image/png",
                data: Data([1])
            )
        }
    }

    private func screenGeometry(width: Int, height: Int) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(width),
                height: Double(height)
            ),
            pixelSize: ScreenPixelSize(width: width, height: height),
            scale: 1
        )
    }

    private func radii(_ value: Double) throws -> DeviceFrameCornerRadii {
        try DeviceFrameCornerRadii(
            topLeft: value,
            topRight: value,
            bottomRight: value,
            bottomLeft: value
        )
    }
}
