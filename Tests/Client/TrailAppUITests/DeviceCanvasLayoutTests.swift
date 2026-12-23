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

    @Test("In a window of its own the device is above the controls, unless something of theirs reaches over it")
    func controlsRiseOverTheDevice() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/118
        #expect(DeviceCanvasLayout.shellZIndex(inWindow: true, controlsOverDevice: false) == 1)
        #expect(DeviceCanvasLayout.shellZIndex(inWindow: true, controlsOverDevice: true) == 0)
        #expect(DeviceCanvasLayout.shellZIndex(inWindow: false, controlsOverDevice: false) == 0)
        #expect(DeviceCanvasLayout.shellZIndex(inWindow: false, controlsOverDevice: true) == 0)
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

    @Test("The shell is centered and fits the view, past the buttons' room")
    func shellRectCentered() {
        let shell = DeviceDrawnShell(aspect: 0.5, buttonRoom: 18)
        // Taller than it needs: width-limited (364 wide), centered vertically.
        let tall = shell.shellRect(in: CGSize(width: 400, height: 1000))
        #expect(tall.width == 364 && tall.height == 728)
        #expect(tall.minX == 18 && tall.minY == 136)
        // Shorter than it needs: height-limited, centered horizontally.
        let short = shell.shellRect(in: CGSize(width: 400, height: 500))
        #expect(short.height == 500 && short.width == 250 && short.minX == 75)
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

@Suite("Device's own window layout")
struct DeviceCanvasWindowLayoutTests {
    @Test("An edge with buttons gets the wide gap; a foldable gets it on both edges")
    func pillGaps() {
        let sideways = DeviceDrawnShell(aspect: 2.1, buttonRoom: 0, verticalButtonRoom: 18, topButtons: true, bottomButtons: true)
        // The shell's slot keeps 18 pt for the buttons already: 40 from the device all the same.
        #expect(DeviceCanvasLayout.pillGaps(shell: sideways, foldable: false) == (top: 22, bottom: 22))
        let upright = DeviceDrawnShell(aspect: 0.46, buttonRoom: 18)
        #expect(DeviceCanvasLayout.pillGaps(shell: upright, foldable: false) == (top: 10, bottom: 10))
        #expect(DeviceCanvasLayout.pillGaps(shell: nil, foldable: true) == (top: 40, bottom: 40))
    }

    @Test("The capsule's room is the bar, its 12 pt margin and the gap; a title bar keeps none in the canvas")
    func topInset() {
        #expect(DeviceCanvasWindow(hasBar: true).topInset(gap: 40) == CGFloat(12 + 38 + 40))
        #expect(DeviceCanvasWindow().topInset(gap: 40) == 0)
    }

    @Test("The room for a foldable open keeps its shape, centered, at least the inset from the sides")
    func foldReservedRect() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 700)
        // Height-limited: 560 tall × 1.4 = 784 wide does not fit 800 − 72, so width-limited at 728.
        let area = CGRect(x: 36, y: 82, width: 728, height: 560)
        let box = DeviceCanvasLayout.foldReservedRect(in: area, bounds: bounds, horizontalInset: 36, aspect: 1.4)
        #expect(box == CGRect(x: 36, y: 362 - 260, width: 728, height: 520))
        // Turned: as tall as the area, centered across.
        let turned = DeviceCanvasLayout.foldReservedRect(in: area, bounds: bounds, horizontalInset: 36, aspect: 1 / 1.4)
        #expect(abs(turned.height - 560) < 0.001 && abs(turned.midX - 400) < 0.001 && abs(turned.width - 400) < 0.001)
    }

    @Test("A foldable's window turns when it is held a quarter from how its pose stands")
    func foldTurned() {
        #expect(DeviceCanvasLayout.foldTurned(holding: "landscapeLeft", stands: "portrait"))
        #expect(!DeviceCanvasLayout.foldTurned(holding: "landscapeRight", stands: "landscapeLeft"))
        #expect(!DeviceCanvasLayout.foldTurned(holding: nil, stands: "portrait"))
        #expect(DeviceCanvasLayout.foldTurned(holding: "portrait", stands: "landscapeRight"))
    }
}

@Suite("Device drawn shell slot")
struct DeviceDrawnShellSlotTests {
    @Test("A slot holds the shell and the rooms beside and over it, both ways")
    func slotForShellHeight() {
        let shell = DeviceDrawnShell(aspect: 2, buttonRoom: 0, verticalButtonRoom: 18)
        #expect(shell.slot(forShellHeight: 300) == CGSize(width: 600, height: 336))
        #expect(shell.shellHeight(forSlot: CGSize(width: 600, height: 336), covering: false) == 300)
        // A slot too wide for the shell: the tallest shell is height-limited, the covering one width-limited.
        #expect(shell.shellHeight(forSlot: CGSize(width: 800, height: 336), covering: false) == 300)
        #expect(shell.shellHeight(forSlot: CGSize(width: 800, height: 336), covering: true) == 400)
    }

    @Test("The shell keeps the room over it too, capped at 6% of the height")
    func shellRectKeepsVerticalRoom() {
        let shell = DeviceDrawnShell(aspect: 2, buttonRoom: 0, verticalButtonRoom: 18)
        #expect(shell.shellRect(in: CGSize(width: 1000, height: 336)) == CGRect(x: 200, y: 18, width: 600, height: 300))
        #expect(shell.fittedHeight(forWidth: 600) == 336)
        #expect(shell.fittedWidth(forHeight: 336) == 600)
    }
}
