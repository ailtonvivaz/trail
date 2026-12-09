import CoreGraphics
import Testing
import TrailRuntime
@testable import TrailIOSSimulatorTools

struct IOSSimulatorAccessibilityHitTestBatchTests {
    @Test("An empty hit-test batch returns without preparing native state")
    func emptyBatchReturnsImmediately() throws {
        var prepareCount = 0
        var cleanupCount = 0

        let results: [Int?] = try IOSSimulatorAccessibilityHitTestBatch.perform(
            points: [],
            prepare: {
                prepareCount += 1
                return 1
            },
            cleanup: { _ in cleanupCount += 1 },
            hitTest: { _, _ in 1 }
        )

        #expect(results.isEmpty)
        #expect(prepareCount == 0)
        #expect(cleanupCount == 0)
    }

    @Test("A hit-test batch prepares once and preserves point order, nils, and cardinality")
    func batchPreservesOrderAndCardinality() throws {
        let points = [
            CGPoint(x: 3, y: 30),
            CGPoint(x: 1, y: 10),
            CGPoint(x: 2, y: 20),
        ]
        var prepareCount = 0
        var cleanupCount = 0
        var observedPoints: [CGPoint] = []

        let results: [Int?] = try IOSSimulatorAccessibilityHitTestBatch.perform(
            points: points,
            prepare: {
                prepareCount += 1
                return "shared-native-context"
            },
            cleanup: { context in
                #expect(context == "shared-native-context")
                cleanupCount += 1
            },
            hitTest: { context, point in
                #expect(context == "shared-native-context")
                observedPoints.append(point)
                return point.x == 1 ? nil : Int(point.x)
            }
        )

        #expect(prepareCount == 1)
        #expect(cleanupCount == 1)
        #expect(observedPoints == points)
        #expect(results.count == points.count)
        #expect(results[0] == 3)
        #expect(results[1] == nil)
        #expect(results[2] == 2)
    }

    @Test("An oversized hit-test batch fails before preparing native state")
    func oversizedBatchFailsBeforePreparation() {
        var prepareCount = 0
        let points = Array(
            repeating: CGPoint.zero,
            count: IOSSimulatorAccessibilityHitTestBatch.maximumPointCount + 1
        )

        #expect(throws: TrailError.self) {
            let _: [Int?] = try IOSSimulatorAccessibilityHitTestBatch.perform(
                points: points,
                prepare: {
                    prepareCount += 1
                    return 1
                },
                cleanup: { _ in },
                hitTest: { _, _ in 1 }
            )
        }
        #expect(prepareCount == 0)
    }
}

struct IOSSimulatorAccessibilityFoldableHitTestTests {
    @Test("Hit-tests address the lit panel's native buffer and display")
    func foldableHitTestSpace() throws {
        let unfolded = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2852.0 / 3, height: 2006.0 / 3),
            pixelSize: ScreenPixelSize(width: 2852, height: 2006),
            scale: 3,
            display: ScreenDisplay(
                identifier: 3, panelCount: 2, posture: .unfolded,
                nativePixelSize: ScreenPixelSize(width: 2006, height: 2852),
                contentRotation: 1
            )
        )
        #expect(IOSSimulatorAccessibilityBridge.hitTestDisplayID(for: unfolded) == 3)
        // Measured live: the reservation field centre, upright (475, 258), is hit at native
        // (258, 475) on the portrait-native inner panel.
        let native = IOSSimulatorAccessibilityBridge.hitTestPoint(
            CGPoint(x: 2852.0 / 6, y: 258),
            geometry: unfolded
        )
        #expect(abs(native.x - 258) < 1e-6)
        #expect(abs(native.y - 2852.0 / 6) < 1e-6)

        let phone = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874),
            pixelSize: ScreenPixelSize(width: 1206, height: 2622),
            scale: 3
        )
        #expect(IOSSimulatorAccessibilityBridge.hitTestDisplayID(for: phone) == 0)
        let same = IOSSimulatorAccessibilityBridge.hitTestPoint(CGPoint(x: 10, y: 20), geometry: phone)
        #expect(same == CGPoint(x: 10, y: 20))
    }
}
