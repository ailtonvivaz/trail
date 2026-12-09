import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidDevice

@Suite("Android scrcpy protocol")
struct AndroidScrcpyProtocolTests {
    @Test("Pins scrcpy 5.0.1 and RESET_VIDEO")
    func pinnedProtocol() {
        #expect(AndroidScrcpyProtocol.serverVersion == "5.0.1")
        #expect(AndroidScrcpyProtocol.resetVideoControlMessage == Data([17]))
        #expect(AndroidScrcpyServerDescriptor.pinned.sha256 == "764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536")
    }

    @Test("Session geometry exposes orientation transitions")
    func geometryOrientation() throws {
        #expect(try AndroidScrcpySessionGeometry(pixelWidth: 1_080, pixelHeight: 2_400).orientation == .portrait)
        #expect(try AndroidScrcpySessionGeometry(pixelWidth: 2_400, pixelHeight: 1_080).orientation == .landscape)
        #expect(throws: AndroidScrcpyProtocolError.self) {
            _ = try AndroidScrcpySessionGeometry(pixelWidth: 0, pixelHeight: 1_080)
        }
    }

    @Test("INJECT_KEYCODE is type 0, action, then big-endian keycode, repeat and meta state")
    func keycodeLayout() throws {
        let home = try AndroidScrcpyControlMessage.keycode(action: .down, keycode: .home).encoded()
        #expect(home == Data([0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0]))
        let appSwitch = try AndroidScrcpyControlMessage.keycode(
            action: .up,
            keycode: .appSwitch,
            repeat: 2,
            metaState: 0x1000
        ).encoded()
        #expect(appSwitch == Data([0, 1, 0, 0, 0, 187, 0, 0, 0, 2, 0, 0, 0x10, 0]))
    }

    @Test("INJECT_TEXT is type 1, a 32-bit length and the UTF-8 bytes, at most 300")
    func textLayout() throws {
        #expect(try AndroidScrcpyControlMessage.text("1111").encoded()
            == Data([1, 0, 0, 0, 4, 0x31, 0x31, 0x31, 0x31]))
        #expect(try AndroidScrcpyControlMessage.text("é").encoded() == Data([1, 0, 0, 0, 2, 0xC3, 0xA9]))
        #expect(throws: TrailError.self) {
            _ = try AndroidScrcpyControlMessage.text(String(repeating: "a", count: 301)).encoded()
        }
        #expect(throws: TrailError.self) { _ = try AndroidScrcpyControlMessage.text("").encoded() }
    }

    @Test("Long text splits into messages of at most 300 bytes, never inside a character")
    func textChunks() {
        let text = String(repeating: "a", count: 299) + "é" + "b"
        let messages = AndroidScrcpyControlMessage.textMessages(text)
        #expect(messages == [.text(String(repeating: "a", count: 299)), .text("éb")])
        #expect(AndroidScrcpyControlMessage.textMessages("").isEmpty)
    }

    @Test("INJECT_TOUCH_EVENT is the 32-byte scrcpy layout (4.0 through 5.0.1) for a generic finger")
    func touchLayout() throws {
        let down = try AndroidScrcpyControlMessage.touch(
            action: .down,
            x: 540,
            y: 1_200,
            screenWidth: 1_080,
            screenHeight: 2_400,
            pressure: 1
        ).encoded()
        #expect(down.count == 32)
        #expect(down == Data([
            2, 0,
            0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE, // POINTER_ID_GENERIC_FINGER (-2)
            0, 0, 0x02, 0x1C, // x 540
            0, 0, 0x04, 0xB0, // y 1200
            0x04, 0x38, // width 1080
            0x09, 0x60, // height 2400
            0xFF, 0xFF, // pressure 1.0
            0, 0, 0, 0, // action button
            0, 0, 0, 0, // buttons
        ]))
        let up = try AndroidScrcpyControlMessage.touch(
            action: .up,
            x: 0,
            y: 0,
            screenWidth: 720,
            screenHeight: 1_280,
            pressure: 0
        ).encoded()
        #expect(up[1] == 1)
        #expect(up[22 ..< 24] == Data([0, 0]))
        #expect(AndroidScrcpyControlMessage.fixedPointPressure(0.5) == 0x8000)
        #expect(throws: TrailError.self) {
            _ = try AndroidScrcpyControlMessage.touch(
                action: .move, x: 1_080, y: 0, screenWidth: 1_080, screenHeight: 2_400, pressure: 1
            ).encoded()
        }
    }
}
