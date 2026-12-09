import CoreGraphics
import Testing
@testable import TrailMirror
@testable import TrailDesktop

@Suite("Hardware button side")
struct DeviceFrameButtonSideTests {
    /// The iPad Pro 13-inch (M5) shell held landscape right, as the resolver returns it.
    private static let iPadLandscape = CGSize(width: 2954, height: 2268)

    @Test("A button near a corner keeps the edge it sticks out of")
    func cornerButtonKeepsItsEdge() {
        // The volume rail on the bottom edge, far to the right, and power on the right edge.
        let volumeUp = CGRect(x: 2650, y: 2220, width: 104, height: 42)
        let power = CGRect(x: 2906, y: 1994, width: 42, height: 126)

        #expect(DeviceFrameButtonSide(volumeUp, in: Self.iPadLandscape) == .bottom)
        #expect(DeviceFrameButtonSide(power, in: Self.iPadLandscape) == .right)
    }

    @Test("Each edge reads as its own side")
    func everyEdge() {
        let size = CGSize(width: 900, height: 1800)

        #expect(DeviceFrameButtonSide(CGRect(x: 6, y: 300, width: 42, height: 100), in: size) == .left)
        #expect(DeviceFrameButtonSide(CGRect(x: 852, y: 500, width: 42, height: 200), in: size) == .right)
        #expect(DeviceFrameButtonSide(CGRect(x: 700, y: 6, width: 126, height: 42), in: size) == .top)
        #expect(DeviceFrameButtonSide(CGRect(x: 200, y: 1752, width: 126, height: 42), in: size) == .bottom)
    }
}
