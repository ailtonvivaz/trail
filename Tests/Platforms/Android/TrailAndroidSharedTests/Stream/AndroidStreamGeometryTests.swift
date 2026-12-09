import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidShared

@Suite("Android stream geometry")
struct AndroidStreamGeometryTests {
    /// A panel at its density (Pixel 10 Pro Fold: 390 dpi).
    private static func panel(width: Int, height: Int, density: Double = 390) throws -> ScreenGeometry {
        let scale = density / 160
        return try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0, y: 0, width: Double(width) / scale, height: Double(height) / scale
            ),
            pixelSize: ScreenPixelSize(width: width, height: height),
            scale: scale
        )
    }

    @Test("A video with its sides rounded to even pixels is the live panel's shape (10 Pro Fold cover)")
    func roundedVideoKeepsShape() throws {
        let cover = try Self.panel(width: 1_080, height: 2_364)
        #expect(AndroidStreamGeometry.sameShape(cover, width: 730, height: 1_600))
        #expect(AndroidStreamGeometry.sameShape(cover, width: 1_080, height: 2_364))
    }

    @Test("Another panel or the panel turned is not the same shape")
    func otherPanelDiffers() throws {
        let cover = try Self.panel(width: 1_080, height: 2_364)
        let inner = try Self.panel(width: 2_076, height: 2_152)
        #expect(!AndroidStreamGeometry.sameShape(inner, width: 730, height: 1_600))
        #expect(!AndroidStreamGeometry.sameShape(cover, width: 1_600, height: 730))
    }

    @Test("The 10 Pro Fold cover's video rounded to 730x1600 still opens a geometry, its viewport from the video")
    func roundedVideoOpensGeometry() throws {
        let cover = try Self.panel(width: 1_080, height: 2_364)
        let encoded = try AndroidStreamGeometry.encoded(width: 730, height: 1_600, declared: cover)
        #expect(encoded.pixelSize == (try ScreenPixelSize(width: 730, height: 1_600)))
        #expect(abs(encoded.viewportInScreenPoints.width - cover.viewportInScreenPoints.width) < 1e-9)
        #expect(abs(encoded.viewportInScreenPoints.height - cover.viewportInScreenPoints.height) < 2)
    }
}
