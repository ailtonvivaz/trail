import SwiftUI
import Testing
@testable import TrailAppUI

@Suite("Device canvas layout")
struct DeviceCanvasLayoutTests {
    @Test("A shell with buttons keeps room for their icons on each side, never less than the layout's own")
    func keepsSidesForIcons() {
        let compact = DeviceCanvasLayout.compact.keepingSides(atLeast: DeviceCanvasLayout.buttonIconMargin)
        #expect(compact.padding.leading == 36)
        #expect(compact.padding.trailing == 36)
        #expect(compact.padding.bottom == DeviceCanvasLayout.compactBottomMargin)

        let wide = DeviceCanvasLayout(spacing: 8, padding: EdgeInsets(top: 0, leading: 50, bottom: 0, trailing: 50))
        #expect(wide.keepingSides(atLeast: 36).padding.leading == 50)
    }

    @Test("The inset beside the shell is the button room, capped at 6% of the width")
    func insetCapsAtSixPercent() {
        let shell = DeviceDrawnShell(aspect: 0.46, buttonRoom: 18)
        #expect(shell.inset(in: CGSize(width: 600, height: 900)).width == 18)
        #expect(shell.inset(in: CGSize(width: 200, height: 900)).width == 12)
        #expect(DeviceDrawnShell(aspect: 0.46, buttonRoom: 0).inset(in: CGSize(width: 600, height: 900)).width == 0)
    }
}

@Suite("Device shell fit")
struct DeviceShellFitTests {
    @Test("The height follows the shell's width after the buttons' room, so no gap is left around it")
    func heightFromShellWidth() {
        // 400 wide, 18 pt of room each side: a 364 pt shell at 0.5 is 728 tall.
        let height = DeviceShellFit.height(forWidth: 400, aspect: 0.5, buttonRoom: 18)
        #expect(height == 728)
        // Narrow: the room is capped at 6% of the width.
        #expect(DeviceShellFit.height(forWidth: 100, aspect: 0.5, buttonRoom: 18) == (100 - 12) / 0.5)
    }
}

@Suite("Device drawn shell sizing")
struct DeviceDrawnShellSizingTests {
    @Test("A width and the height it gives agree both ways")
    func widthAndHeightAgree() {
        let shell = DeviceDrawnShell(aspect: 0.5, buttonRoom: 18)
        let width = shell.fittedWidth(forHeight: 700)
        #expect(abs(shell.fittedHeight(forWidth: width) - 700) < 0.001)
    }
}
