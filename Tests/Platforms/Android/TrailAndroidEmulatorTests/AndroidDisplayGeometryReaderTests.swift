import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android display geometry over ADB")
struct AndroidDisplayGeometryReaderTests {
    private static let portraitDump = """
    DISPLAY MANAGER (dumpsys display)
      mOnlyCore=false
    Logical Displays: size=1
      Display 0:
        mDisplayId=0
        mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0", displayGroupId 0, FLAG_SECURE, real 1080 x 2400, largest app 1080 x 2400, smallest app 1080 x 2400, modes [{id=1, width=1080, height=2400, fps=60.0}], rotation 0, state ON, density 420 (420.0 x 420.0) dpi, layerStack 0}
        mOverrideDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0", displayGroupId 0, FLAG_SECURE, real 1080 x 2400, largest app 2400 x 2337, smallest app 1080 x 1017, modes [{id=1, width=1080, height=2400, fps=60.0}], rotation 0, state ON, density 420 (420.0 x 420.0) dpi, layerStack 0}
    """

    @Test("The window manager's DisplayInfo gives the Runner's geometry: real pixels over dpi/160")
    func portraitFromDumpsys() throws {
        let geometry = try #require(try AndroidDisplayGeometryReader.geometry(
            fromDumpsysDisplay: Self.portraitDump
        ))
        // What the Runner reports for the same display (`screenGeometryFromPixels`).
        let runner = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 1_080 / 2.625, height: 2_400 / 2.625),
            pixelSize: ScreenPixelSize(width: 1_080, height: 2_400),
            scale: 2.625,
            display: ScreenDisplay(
                identifier: 0,
                panelCount: 1,
                posture: nil,
                nativePixelSize: ScreenPixelSize(width: 1_080, height: 2_400),
                contentRotation: 0
            )
        )
        #expect(geometry == runner)
        #expect(geometry.orientation == .portrait)
    }

    private static let roundedCorners = "roundedCorners RoundedCorners{[RoundedCorner{position=TopLeft, radius=95, center=Point(95, 95)}, RoundedCorner{position=TopRight, radius=95, center=Point(985, 95)}, RoundedCorner{position=BottomRight, radius=95, center=Point(985, 2305)}, RoundedCorner{position=BottomLeft, radius=95, center=Point(95, 2305)}]}"

    @Test("The default display's official rounded corners travel with the geometry")
    func cornerRadiiFromDisplayInfo() throws {
        let withCorners = Self.portraitDump.replacingOccurrences(
            of: "rotation 0, state ON, density 420 (420.0 x 420.0) dpi, layerStack 0}",
            with: "rotation 0, state ON, density 420 (420.0 x 420.0) dpi, layerStack 0, \(Self.roundedCorners)}"
        )
        let geometry = try #require(try AndroidDisplayGeometryReader.geometry(fromDumpsysDisplay: withCorners))
        #expect(geometry.cornerRadii == (try ScreenCornerRadii(
            topLeft: 95, topRight: 95, bottomRight: 95, bottomLeft: 95
        )))
    }

    @Test("Distinct corners keep their own radius; a turned natural display turns them back")
    func distinctCornersTurnWithTheDisplay() throws {
        let line = "DisplayInfo{displayId 0, rotation 0, roundedCorners RoundedCorners{[RoundedCorner{position=TopLeft, radius=10, center=Point(10, 10)}, RoundedCorner{position=TopRight, radius=20, center=Point(0, 0)}, RoundedCorner{position=BottomRight, radius=30, center=Point(0, 0)}, RoundedCorner{position=BottomLeft, radius=40, center=Point(0, 0)}]}}"
        let radii = try #require(AndroidDisplayGeometryReader.cornerRadii(inDisplayInfo: line))
        #expect(radii == (try ScreenCornerRadii(topLeft: 10, topRight: 20, bottomRight: 30, bottomLeft: 40)))
        let turned = radii.turned(clockwiseQuarterTurns: 1)
        #expect(turned == (try ScreenCornerRadii(topLeft: 40, topRight: 10, bottomRight: 20, bottomLeft: 30)))
        #expect(turned.turned(clockwiseQuarterTurns: -1) == radii)
    }

    @Test("No corners, a missing corner or all-zero radii report none")
    func absentOrZeroCorners() throws {
        #expect(AndroidDisplayGeometryReader.cornerRadii(inDisplayInfo: "DisplayInfo{displayId 0}") == nil)
        let zero = Self.roundedCorners.replacingOccurrences(of: "radius=95", with: "radius=0")
        #expect(AndroidDisplayGeometryReader.cornerRadii(inDisplayInfo: "DisplayInfo{ \(zero)}") == nil)
        let missing = Self.roundedCorners.replacingOccurrences(of: "position=BottomLeft", with: "position=Other")
        #expect(AndroidDisplayGeometryReader.cornerRadii(inDisplayInfo: "DisplayInfo{ \(missing)}") == nil)
        let geometry = try #require(try AndroidDisplayGeometryReader.geometry(fromDumpsysDisplay: Self.portraitDump))
        #expect(geometry.cornerRadii == nil)
    }

    @Test("A turned display reports its turned real size from the override, not the base")
    func landscapeOverrideWins() throws {
        let dump = Self.portraitDump.replacingOccurrences(
            of: "mOverrideDisplayInfo=DisplayInfo{\"Built-in Screen\", displayId 0\", displayGroupId 0, FLAG_SECURE, real 1080 x 2400",
            with: "mOverrideDisplayInfo=DisplayInfo{\"Built-in Screen\", displayId 0\", displayGroupId 0, FLAG_SECURE, real 2400 x 1080"
        )
        let geometry = try #require(try AndroidDisplayGeometryReader.geometry(fromDumpsysDisplay: dump))
        #expect(geometry.pixelSize == (try ScreenPixelSize(width: 2_400, height: 1_080)))
        #expect(geometry.orientation == .landscape)
    }

    @Test("An interface turned on a device held still reports the turn, as the Runner does")
    func turnedInterfaceCarriesItsRotation() throws {
        let dump = Self.portraitDump.replacingOccurrences(
            of: "real 1080 x 2400, largest app 2400 x 2337, smallest app 1080 x 1017, modes [{id=1, width=1080, height=2400, fps=60.0}], rotation 0",
            with: "real 2400 x 1080, largest app 2400 x 2337, smallest app 1080 x 1017, modes [{id=1, width=1080, height=2400, fps=60.0}], rotation 1"
        )
        let geometry = try #require(try AndroidDisplayGeometryReader.geometry(fromDumpsysDisplay: dump))
        let display = try #require(geometry.display)
        #expect(display.panelCount == 1)
        #expect(display.nativePixelSize == (try ScreenPixelSize(width: 1_080, height: 2_400)))
        // ROTATION_90 draws the interface a quarter turn clockwise on the panel: three clockwise
        // turns bring the native buffer upright (`AndroidFoldPanelLayout.contentRotation`).
        #expect(display.contentRotation == 3)
    }

    @Test("Another display's info is never taken for the default display")
    func ignoresOtherDisplays() throws {
        let dump = """
          mOverrideDisplayInfo=DisplayInfo{"Virtual", displayId 2, real 640 x 480, density 160 (160.0 x 160.0) dpi}
        """
        #expect(try AndroidDisplayGeometryReader.geometry(fromDumpsysDisplay: dump) == nil)
    }

    @Test("wm size and density are the fallback, overrides first")
    func wmFallback() throws {
        let geometry = try #require(try AndroidDisplayGeometryReader.geometry(
            wmSize: "Physical size: 1080x2400\nOverride size: 720x1600\n",
            wmDensity: "Physical density: 420\nOverride density: 320\n"
        ))
        #expect(geometry.pixelSize == (try ScreenPixelSize(width: 720, height: 1_600)))
        #expect(geometry.scale == 2)
        #expect(geometry.viewportInScreenPoints == (try ScreenRect(x: 0, y: 0, width: 360, height: 800)))
        #expect(try AndroidDisplayGeometryReader.geometry(wmSize: "", wmDensity: "") == nil)
    }
}
