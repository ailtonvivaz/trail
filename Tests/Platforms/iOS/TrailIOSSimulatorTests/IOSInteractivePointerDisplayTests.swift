import CoreGraphics
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

/// A live gesture on a turned single-panel device: the digitizer stays native (portrait) while
/// the interface turns, so the gesture maps through the same display a finite tap does.
/// Regression: on iPad Pro 13-inch in landscape the mirror's drawing landed elsewhere
/// because a single panel's gesture went to the digitizer unrotated.
@Suite("Interactive pointer display")
struct IOSInteractivePointerDisplayTests {
    private static func portraitSeed() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 1032, height: 1376),
            pixelSize: ScreenPixelSize(width: 2064, height: 2752),
            scale: 2
        )
    }

    private static func turned(_ turns: Int) throws -> ScreenGeometry {
        var witness = IOSSingleDisplayTurn()
        witness.reported(interfaceTurns: turns, screenID: 1)
        return try witness.applied(to: portraitSeed())
    }

    @Test("A gesture and a finite tap land on the same digitizer point", arguments: 0 ... 3)
    func gestureMatchesFiniteTap(turns: Int) throws {
        let geometry = try Self.turned(turns)
        let display = IOSSimulatorInputPlan.interactivePointerDisplay(
            multiPanelDisplay: nil,
            liveGeometry: geometry,
            hostWitness: try Self.portraitSeed()
        )
        for point in [try NormalizedPoint(x: 0.9, y: 0.1), try NormalizedPoint(x: 0.25, y: 0.7)] {
            let gesture = IOSSimulatorInputPlan.digitizerPoint(point, display: display)
            let tap = try IOSSimulatorInputPlan.resolvedPoints(for: .tap(point: point), geometry: geometry).start
            #expect(gesture == tap)
        }
    }

    @Test("Landscape maps the upright point to the native digitizer, not through unchanged")
    func landscapeIsRotated() throws {
        let display = IOSSimulatorInputPlan.interactivePointerDisplay(
            multiPanelDisplay: nil,
            liveGeometry: try Self.turned(1),
            hostWitness: try Self.portraitSeed()
        )
        let point = IOSSimulatorInputPlan.digitizerPoint(try NormalizedPoint(x: 0.9, y: 0.1), display: display)
        #expect(display?.contentRotation == 1)
        #expect(abs(point.x - 0.1) < 1e-9)
        #expect(abs(point.y - 0.1) < 1e-9)
    }

    @Test("Without a live stream the host's witness of the turn stands")
    func hostWitnessWithoutStream() throws {
        let display = IOSSimulatorInputPlan.interactivePointerDisplay(
            multiPanelDisplay: nil,
            liveGeometry: nil,
            hostWitness: try Self.turned(3)
        )
        #expect(display?.contentRotation == 3)
    }

    @Test("A multi-panel device keeps the lit panel it resolved")
    func multiPanelKeepsLitPanel() throws {
        let lit = try ScreenDisplay(
            identifier: 2,
            panelCount: 2,
            posture: .unfolded,
            nativePixelSize: ScreenPixelSize(width: 2064, height: 2752),
            contentRotation: 2
        )
        let display = IOSSimulatorInputPlan.interactivePointerDisplay(
            multiPanelDisplay: lit,
            liveGeometry: try Self.turned(1),
            hostWitness: try Self.portraitSeed()
        )
        #expect(display == lit)
    }
}
