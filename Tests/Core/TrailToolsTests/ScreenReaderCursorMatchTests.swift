import CoreGraphics
import Testing
import TrailRuntime
@testable import TrailTools

@Suite("Screen reader cursor match")
struct ScreenReaderCursorMatchTests {
    private func node(_ index: Int, _ x: Double, _ y: Double, _ width: Double, _ height: Double) throws -> AccessibilityNode {
        try AccessibilityNode(
            index: index, depth: 1, label: "same label",
            frameInScreenPoints: try ScreenRect(x: x, y: y, width: width, height: height)
        )
    }

    @Test("The cursor finds its element by the same frame, else by most overlap, never by text")
    func cursorNode() throws {
        let row = try node(1, 16, 300, 370, 44)
        let screen = try node(0, 0, 0, 402, 874)
        let nodes = [screen, row]
        #expect(ScreenReaderCursorMatch.node(for: CGRect(x: 16, y: 300, width: 370, height: 44), in: nodes) == row)
        // VoiceOver pads some frames a few points.
        #expect(ScreenReaderCursorMatch.node(for: CGRect(x: 12, y: 297, width: 378, height: 50), in: nodes) == row)
        // Nothing overlaps enough: no id rather than a guess.
        #expect(ScreenReaderCursorMatch.node(for: CGRect(x: 100, y: 600, width: 50, height: 20), in: nodes) == nil)
    }

    @Test("The frame is a fraction of the viewport, clamped; no viewport size means no frame")
    func normalizedFrame() throws {
        let viewport = try ScreenRect(x: 0, y: 0, width: 400, height: 800)
        let frame = try ScreenReaderCursorMatch.normalizedFrame(
            of: CGRect(x: 100, y: 200, width: 200, height: 400), in: viewport
        )
        #expect(frame == (try NormalizedRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)))
        let overflowing = try ScreenReaderCursorMatch.normalizedFrame(
            of: CGRect(x: 300, y: 700, width: 400, height: 400), in: viewport
        )
        #expect(overflowing == (try NormalizedRect(x: 0.75, y: 0.875, width: 0.25, height: 0.125)))
        let empty = try ScreenReaderCursorMatch.normalizedFrame(
            of: CGRect(x: 0, y: 0, width: 1, height: 1), in: try ScreenRect(x: 0, y: 0, width: 0, height: 0)
        )
        #expect(empty == nil)
    }

    @Test("A cursor move to an element aims at its frame's centre by the tree's id or identifier, normalized by the viewport (B32)")
    func activationPointOfElement() throws {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 400, height: 800), scale: 3
        )
        let row = try node(1, 100, 200, 200, 400)
        let tree = try AccessibilityTreePayload(geometry: geometry, nodes: [try node(0, 0, 0, 400, 800), row])
        let byID = try ScreenReaderCursorMatch.activationPoint(ofElement: "e1", in: tree)
        #expect(byID == (try NormalizedPoint(x: 0.5, y: 0.5)))
        do {
            _ = try ScreenReaderCursorMatch.activationPoint(ofElement: "e9", in: tree)
            Issue.record("Expected target_not_found")
        } catch let error as TrailError {
            #expect(error.code == .targetNotFound)
        }
    }
}
