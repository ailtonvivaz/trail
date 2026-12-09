import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

/// android-mirror-rotation: a foldable's display is read when the stream epoch starts and can be a
/// turn behind or ahead of its frames. The epoch carries the turn its frames were made upright
/// with, or its display did not fit them and the epoch went out declaring no turn at all.
@Suite("Android stream epoch declares its own interface turn")
struct AndroidStreamGeometryTurnTests {
    /// Trail_Pixel_10_Pro_Fold, inner panel lit, read while the interface was still landscape.
    private static func staleLandscapeRead() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2_152 / 2.4375, height: 2_076 / 2.4375),
            pixelSize: ScreenPixelSize(width: 2_152, height: 2_076),
            scale: 2.4375,
            devicePhysicalOrientation: .landscapeLeft,
            display: ScreenDisplay(
                identifier: 0,
                panelCount: 2,
                posture: .unfolded,
                nativePixelSize: ScreenPixelSize(width: 2_076, height: 2_152),
                contentRotation: 3
            )
        )
    }

    @Test("A portrait epoch keeps the panel's display at the frames' turn, not the read's")
    func staleFoldableReadTakesTheFramesTurn() throws {
        let declared = try AndroidStreamGeometry.declared(Self.staleLandscapeRead(), surfaceRotation: 0)
        let geometry = try AndroidStreamGeometry.encoded(width: 1_543, height: 1_600, declared: declared)

        #expect(geometry.display?.contentRotation == 0)
        #expect(geometry.display?.panelCount == 2)
        #expect(geometry.display?.nativePixelSize == (try ScreenPixelSize(width: 2_076, height: 2_152)))
    }

    @Test("Without the turn the stale display does not fit the frames and the epoch declares none")
    func staleReadAloneDropsTheDisplay() throws {
        let geometry = try AndroidStreamGeometry.encoded(width: 1_543, height: 1_600, declared: Self.staleLandscapeRead())
        #expect(geometry.display == nil)
    }

    @Test("A read already at the frames' turn is kept as is")
    func matchingReadUnchanged() throws {
        let read = try Self.staleLandscapeRead()
        #expect(try AndroidStreamGeometry.declared(read, surfaceRotation: 1) == read)
    }
}
