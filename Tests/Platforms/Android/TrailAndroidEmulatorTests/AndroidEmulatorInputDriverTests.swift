import Foundation
import Testing
import TrailAndroidEmulatorControl
import TrailRuntime

@testable import TrailAndroidEmulator

@Suite("Android Emulator input driver")
struct AndroidEmulatorInputDriverTests {
    @Test("Upright points land on the native panel whatever the interface rotation")
    func nativePixels() throws {
        let point = try NormalizedPoint(x: 0.5, y: 0.15)
        let upright = AndroidEmulatorInputLayout(nativeWidth: 1_080, nativeHeight: 2_400, surfaceRotation: 0)
        #expect(upright.touchCoordinate(of: point) == (540, 360))
        // Measured live (Emulator 37.2, ROTATION_90): the search bar at upright (1200, 162) of a
        // 2400×1080 interface is native (918, 1200).
        let turned = AndroidEmulatorInputLayout(nativeWidth: 1_080, nativeHeight: 2_400, surfaceRotation: 1)
        let measured = turned.touchCoordinate(of: try NormalizedPoint(x: 1_200.0 / 2_400, y: 162.0 / 1_080))
        #expect(abs(measured.x - 918) <= 1 && abs(measured.y - 1_200) <= 1)
        // ROTATION_90 draws the interface's top-left at the panel's top-right (the status-bar clock
        // in the raw frame); ROTATION_270 at its bottom-left.
        #expect(turned.touchCoordinate(of: try NormalizedPoint(x: 0, y: 0)) == (1_079, 0))
        let opposite = AndroidEmulatorInputLayout(nativeWidth: 1_080, nativeHeight: 2_400, surfaceRotation: 3)
        #expect(opposite.touchCoordinate(of: try NormalizedPoint(x: 0, y: 0)) == (0, 2_399))
        let upsideDown = AndroidEmulatorInputLayout(nativeWidth: 1_080, nativeHeight: 2_400, surfaceRotation: 2)
        #expect(upsideDown.touchCoordinate(of: try NormalizedPoint(x: 0, y: 0)) == (1_079, 2_399))
    }

    @Test("A folded foldable's cover is put in the Emulator's touch space, the inner panel")
    func coverInTouchSpace() throws {
        // Measured live (Emulator 37.2, Pixel 10 Pro Fold folded, ROTATION_90): a two-finger tap at
        // upright (0.8, 0.31) must reach raw (22609, 26214) of 32768; sent in the cover's own pixels it
        // reached (11758, 28792), the Emulator scaling by `hw.lcd` 2076 x 2152.
        let panel = try #require(AndroidEmulatorTouchPanel(width: 2_076, height: 2_152))
        let cover = AndroidEmulatorInputLayout(
            nativeWidth: 1_080, nativeHeight: 2_364, surfaceRotation: 1, touchPanel: panel
        )
        let touch = cover.touchCoordinate(of: try NormalizedPoint(x: 0.8, y: 0.31))
        let raw = (x: Double(touch.x) / 2_076 * 32_768, y: Double(touch.y) / 2_152 * 32_768)
        #expect(abs(raw.x - 22_609) < 20 && abs(raw.y - 26_214) < 20)
        // The screen's shape stays the cover's.
        #expect(cover.nativeWidth == 1_080 && cover.nativeHeight == 2_364)
    }

    @Test("The touch space is read from the running Emulator's ini")
    func touchPanelFromIni() {
        let ini = "hw.lcd.density = 390\nhw.lcd.width = 2076\nhw.lcd.height = 2152\nhw.displayRegion.0.1.width = 1080\n"
        #expect(AndroidEmulatorTouchPanel.parse(ini: ini) == AndroidEmulatorTouchPanel(width: 2_076, height: 2_152))
        #expect(AndroidEmulatorTouchPanel.parse(ini: "hw.lcd.width=1080\nhw.lcd.height=2400")
            == AndroidEmulatorTouchPanel(width: 1_080, height: 2_400))
        #expect(AndroidEmulatorTouchPanel.parse(ini: "hw.lcd.width = 1080\n") == nil)
    }

    @Test("The native panel is the upright geometry turned back")
    func layoutFromGeometry() throws {
        let landscape = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 914.3, height: 411.4),
            pixelSize: ScreenPixelSize(width: 2_400, height: 1_080),
            scale: 2.625
        )
        let layout = try AndroidEmulatorInputLayout(uprightGeometry: landscape, surfaceRotation: 1)
        #expect(layout.nativeWidth == 1_080 && layout.nativeHeight == 2_400)
    }

    @Test("Text the Emulator cannot translate is refused, not half-typed")
    func asciiOnly() throws {
        try AndroidEmulatorInputDriver.requireTranslatable("1111 abc!~")
        #expect(throws: TrailError.self) { try AndroidEmulatorInputDriver.requireTranslatable("senha ç") }
        #expect(throws: TrailError.self) { try AndroidEmulatorInputDriver.requireTranslatable("line\n") }
    }

    @Test("Modifiers map to w3c names in stable order: Option is Alt, Command is Meta")
    func modifierNames() {
        #expect(AndroidEmulatorInputDriver.modifierNames(for: []) == [])
        #expect(AndroidEmulatorInputDriver.modifierNames(for: [.shift]) == ["Shift"])
        #expect(
            AndroidEmulatorInputDriver.modifierNames(for: [.command, .option, .control, .shift])
                == ["Shift", "Control", "Alt", "Meta"]
        )
    }

    @Test("Keys map to the w3c names the Emulator translates")
    func keyNames() {
        #expect(AndroidEmulatorInputDriver.keyName(for: .return) == "Enter")
        #expect(AndroidEmulatorInputDriver.keyName(for: .deleteBackward) == "Backspace")
        #expect(AndroidEmulatorInputDriver.keyName(for: .space) == " ")
        #expect(AndroidEmulatorInputDriver.keyName(for: .arrowLeft) == "ArrowLeft")
    }
}
