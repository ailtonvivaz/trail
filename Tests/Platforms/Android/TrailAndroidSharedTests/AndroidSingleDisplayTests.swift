import Testing
import TrailRuntime

@testable import TrailAndroidShared

@Suite("Android single-panel display")
struct AndroidSingleDisplayTests {
    private static func upright(width: Int, height: Int) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: Double(width) / 2.625, height: Double(height) / 2.625),
            pixelSize: ScreenPixelSize(width: width, height: height),
            scale: 2.625,
            devicePhysicalOrientation: .portrait
        )
    }

    @Test("Each Surface rotation gives the native buffer and the turn that brings it upright")
    func everyRotation() throws {
        let native = try ScreenPixelSize(width: 1_080, height: 2_400)
        let landscape = try ScreenPixelSize(width: 2_400, height: 1_080)
        for (surface, upright, turns) in [(0, native, 0), (1, landscape, 3), (2, native, 2), (3, landscape, 1)] {
            let display = try AndroidSingleDisplay.display(upright: upright, surfaceRotation: surface)
            #expect(display.nativePixelSize == native)
            #expect(display.contentRotation == turns)
            #expect(display.panelCount == 1 && !display.isFoldable)
        }
        #expect(throws: TrailError.self) {
            try AndroidSingleDisplay.display(upright: native, surfaceRotation: 4)
        }
    }

    @Test("The shell is resolved for the panel at rest, whatever the interface's turn")
    func naturalGeometry() throws {
        // An app that keeps landscape on a device held in portrait.
        let turned = try AndroidSingleDisplay.geometry(try Self.upright(width: 2_400, height: 1_080), surfaceRotation: 1)
        let natural = try AndroidSingleDisplay.natural(turned)
        #expect(natural.pixelSize == (try ScreenPixelSize(width: 1_080, height: 2_400)))
        #expect(natural.orientation == .portrait)
        #expect(natural.display?.contentRotation == 0)
        #expect(natural.devicePhysicalOrientation == .portrait)

        // Unturned, or without a display, the geometry stays as it is.
        let unturned = try AndroidSingleDisplay.geometry(try Self.upright(width: 1_080, height: 2_400), surfaceRotation: 0)
        #expect(try AndroidSingleDisplay.natural(unturned) == unturned)
        let bare = try Self.upright(width: 2_400, height: 1_080)
        #expect(try AndroidSingleDisplay.natural(bare) == bare)
    }
}

extension AndroidSingleDisplayTests {
    @Test("A resampled stream keeps the panel's own buffer as the native size")
    func resampledStreamKeepsTheNativeBuffer() throws {
        let native = try ScreenPixelSize(width: 1_080, height: 2_400)
        let video = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 1_600 / 1.75, height: 720 / 1.75),
            pixelSize: ScreenPixelSize(width: 1_600, height: 720),
            scale: 1.75
        )
        let decorated = try AndroidSingleDisplay.geometry(video, surfaceRotation: 1, native: native)
        #expect(decorated.display?.nativePixelSize == native)
        #expect(decorated.display?.contentRotation == 3)
        // Another panel's buffer (another shape) is left out, not trusted.
        let other = try ScreenPixelSize(width: 1_000, height: 1_000)
        let derived = try AndroidSingleDisplay.geometry(video, surfaceRotation: 1, native: other)
        #expect(derived.display?.nativePixelSize == (try ScreenPixelSize(width: 720, height: 1_600)))
    }
}

extension AndroidSingleDisplayTests {
    @Test("Without a declared display the native buffer is the full pixels turned back")
    func nativeFromDeclaredPixels() throws {
        let landscape = try Self.upright(width: 2_400, height: 1_080)
        #expect(AndroidSingleDisplay.nativePixelSize(of: landscape, surfaceRotation: 1)
            == (try ScreenPixelSize(width: 1_080, height: 2_400)))
        #expect(AndroidSingleDisplay.nativePixelSize(of: landscape, surfaceRotation: 0)
            == (try ScreenPixelSize(width: 2_400, height: 1_080)))
        let declared = try AndroidSingleDisplay.geometry(landscape, surfaceRotation: 1)
        #expect(AndroidSingleDisplay.nativePixelSize(of: declared, surfaceRotation: 3)
            == (try ScreenPixelSize(width: 1_080, height: 2_400)))
    }

    @Test("Corner radii survive the display turn, the natural panel and the encoded stream")
    func cornerRadiiTravel() throws {
        let radii = try ScreenCornerRadii(topLeft: 10, topRight: 20, bottomRight: 30, bottomLeft: 40)
        let landscape = try Self.upright(width: 2_400, height: 1_080).withCornerRadii(radii)
        let turned = try AndroidSingleDisplay.geometry(landscape, surfaceRotation: 1)
        #expect(turned.cornerRadii == radii)
        // The panel at rest is the upright picture turned back by contentRotation (3 clockwise).
        let natural = try AndroidSingleDisplay.natural(turned)
        #expect(natural.cornerRadii == radii.turned(clockwiseQuarterTurns: -3))
        // An encoded stream resamples the pixels, so the radii scale with them.
        let encoded = try AndroidStreamGeometry.encoded(width: 1_200, height: 540, declared: turned)
        #expect(encoded.cornerRadii == (try ScreenCornerRadii(topLeft: 5, topRight: 10, bottomRight: 15, bottomLeft: 20)))
        #expect(try turned.withoutDisplay().cornerRadii == radii)
    }
}
