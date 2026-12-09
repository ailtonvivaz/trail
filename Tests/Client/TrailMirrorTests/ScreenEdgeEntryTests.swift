import CoreGraphics
import Testing
@testable import TrailMirror

@Suite("Screen edge entry")
struct ScreenEdgeEntryTests {
    /// A 100×200 screen at (50, 50) in view space; device points normalized, nil off it.
    private static func devicePoint(_ point: CGPoint) -> CGPoint? {
        let screen = CGRect(x: 50, y: 50, width: 100, height: 200)
        guard screen.contains(point) else { return nil }
        return CGPoint(x: (point.x - screen.minX) / screen.width, y: (point.y - screen.minY) / screen.height)
    }

    @Test("a drag from below the screen starts just inside its bottom edge, not at the first point inside")
    func fromBelow() throws {
        let entry = try #require(ScreenEdgeEntry.point(
            from: CGPoint(x: 100, y: 270),
            to: CGPoint(x: 100, y: 180),
            devicePoint: Self.devicePoint
        ))
        #expect(entry.y > 0.995 && entry.y < 1)
        #expect(abs(entry.x - 0.5) < 0.001)
    }

    @Test("still off the screen: no entry")
    func stillOutside() {
        #expect(ScreenEdgeEntry.point(from: CGPoint(x: 100, y: 300), to: CGPoint(x: 100, y: 260), devicePoint: Self.devicePoint) == nil)
    }
}
