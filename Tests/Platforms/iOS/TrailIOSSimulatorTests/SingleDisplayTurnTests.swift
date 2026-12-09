import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("Single display turn (host witness)")
struct SingleDisplayTurnTests {
    private static func portrait() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874),
            pixelSize: ScreenPixelSize(width: 1206, height: 2622),
            scale: 3
        )
    }

    @Test("The host seed turns to the interface rotation CoreDevice reports")
    func turnsSeedToInterface() throws {
        var turn = IOSSingleDisplayTurn()
        turn.reported(interfaceTurns: 1, screenID: 1)
        let geometry = try turn.applied(to: Self.portrait())
        #expect(geometry.pixelSize == (try ScreenPixelSize(width: 2622, height: 1206)))
        #expect(geometry.display?.contentRotation == 1)
        #expect(geometry.display?.nativePixelSize == (try ScreenPixelSize(width: 1206, height: 2622)))
        #expect(geometry.devicePhysicalOrientation == .landscapeRight)
    }

    @Test("A turn the interface refuses stays held: upside down over a portrait interface")
    func heldUpsideDownOverPortrait() throws {
        var turn = IOSSingleDisplayTurn()
        turn.reported(interfaceTurns: 0, screenID: 1)
        turn.held = .portraitUpsideDown
        let geometry = try turn.applied(to: Self.portrait())
        #expect(geometry.display?.contentRotation == 0)
        #expect(geometry.devicePhysicalOrientation == .portraitUpsideDown)
    }

    @Test("A turn made elsewhere drops the held orientation; one it stands for keeps it")
    func elsewhereDropsHeld() {
        var turn = IOSSingleDisplayTurn()
        turn.reported(interfaceTurns: 0, screenID: 1)
        turn.held = .landscapeRight
        turn.reported(interfaceTurns: 1, screenID: 1)
        #expect(turn.physicalOrientation == .landscapeRight)
        turn.held = .portraitUpsideDown
        turn.reported(interfaceTurns: 3, screenID: 1)
        #expect(turn.held == nil)
        #expect(turn.physicalOrientation == .landscapeLeft)
    }

    @Test("The guest's own reading outranks the host witness")
    func guestReadingWins() throws {
        var turn = IOSSingleDisplayTurn()
        turn.reported(interfaceTurns: 1, screenID: 1)
        turn.held = .landscapeRight
        let runner = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 874, height: 402),
            pixelSize: ScreenPixelSize(width: 2622, height: 1206),
            scale: 3,
            devicePhysicalOrientation: .portraitUpsideDown,
            display: ScreenDisplay(
                identifier: 1,
                panelCount: 1,
                posture: nil,
                nativePixelSize: ScreenPixelSize(width: 1206, height: 2622),
                contentRotation: 1
            )
        )
        #expect(try turn.applied(to: runner) == runner)
    }
}
