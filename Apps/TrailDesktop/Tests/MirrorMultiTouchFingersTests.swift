import AppKit
import Testing
import TrailGestureGeometry
@testable import TrailDesktop

@Suite("Mirror Multi-Touch Fingers")
@MainActor
struct MirrorMultiTouchFingersTests {
    /// A device screen 443 × 970 (a folded Pixel Fold, upright) drawn turned a quarter counter-clockwise, as the
    /// 3D mirror shows it lying down, 2 view points per device point; the very corners and edges are hidden, as
    /// the 3D mirror's ray-back check hides them.
    private static let width = 443.0, height = 970.0
    private static func lyingGeometry(screenAspect: Double?) -> MirrorMultiTouchGeometry {
        MirrorMultiTouchGeometry(
            devicePoint: { _ in nil },
            viewPoint: { p in
                guard p.x > 0.01, p.x < 0.99, p.y > 0.01, p.y < 0.99 else { return nil }
                // Device top at the view's left, device left at the view's bottom.
                return CGPoint(x: 100 + p.y * height * 2, y: 100 + (1 - p.x) * width * 2)
            },
            ringShape: nil,
            screenAspect: { screenAspect }
        )
    }

    @Test("The ⌥ + 5 hand is laid out on the screen's own shape, as the CLI lays it")
    func handUsesScreenAspect() {
        let fingers = MirrorMultiTouchFingers()
        fingers.viewSize = CGSize(width: 2400, height: 2700)
        fingers.geometry = Self.lyingGeometry(screenAspect: Self.width / Self.height)
        fingers.rowCount = 5

        let points = fingers.touchPoints(at: CGPoint(x: 0.5, y: 0.3))
        let expected = FingertipLayout.points(fingers: 5, aroundX: 0.5, y: 0.3, aspect: Self.width / Self.height)

        #expect(points.count == 5)
        for (point, want) in zip(points, expected) {
            #expect(abs(point.x - want.x) < 1e-9)
            #expect(abs(point.y - want.y) < 1e-9)
        }
    }

    @Test("Without the screen's shape, the projection measured inside the screen stands in, never the view")
    func projectionIgnoresHiddenCorners() {
        let fingers = MirrorMultiTouchFingers()
        fingers.viewSize = CGSize(width: 2400, height: 2700)
        fingers.geometry = Self.lyingGeometry(screenAspect: nil)

        let size = fingers.screenViewSize
        #expect(abs(size.width - Self.width * 2) < 1e-6)
        #expect(abs(size.height - Self.height * 2) < 1e-6)
    }

    @Test("Only ⌥ alone starts the fingers; a drag that runs ignores the other keys")
    func onlyOptionAloneShowsFingers() {
        #expect(MirrorMultiTouchFingers.showsFingers(.option, isDragging: false))
        #expect(MirrorMultiTouchFingers.showsFingers([.option, .capsLock], isDragging: false))
        for extra: NSEvent.ModifierFlags in [.control, .shift, .command] {
            #expect(!MirrorMultiTouchFingers.showsFingers([.option, extra], isDragging: false))
            #expect(MirrorMultiTouchFingers.showsFingers([.option, extra], isDragging: true))
            #expect(!MirrorMultiTouchFingers.showsFingers(extra, isDragging: true))
        }
    }
}
