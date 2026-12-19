import Foundation
import TrailRuntime

/// Both Android providers send these USB boot keyboard reports through the system input
/// filter, where TalkBack can intercept the shortcut before the app receives it.
package enum AndroidUHIDKeyboard {
    /// The USB HID boot keyboard: one modifier byte, one reserved byte, six key usages (the same
    /// descriptor scrcpy's own client uses for `--keyboard=uhid`).
    package static let reportDescriptor = Data([
        0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00,
        0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02, 0x95, 0x01, 0x75, 0x08, 0x81, 0x01,
        0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x95, 0x05, 0x75, 0x01, 0x91, 0x02, 0x95, 0x01,
        0x75, 0x03, 0x91, 0x01, 0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x15, 0x00, 0x25, 0x65,
        0x75, 0x08, 0x95, 0x06, 0x81, 0x00, 0xC0,
    ])

    /// The reports of one chord: modifiers down, the key with them, the key up, everything up.
    package static func reports(for shortcut: AndroidTalkBackShortcut) throws -> [Data] {
        var modifiers: UInt8 = 0
        for modifier in shortcut.modifiers {
            modifiers |= try modifierBit(modifier)
        }
        let usage = try usage(shortcut.key)
        return [
            report(modifiers: modifiers, usage: 0),
            report(modifiers: modifiers, usage: usage),
            report(modifiers: modifiers, usage: 0),
            report(modifiers: 0, usage: 0),
        ]
    }

    package static func report(modifiers: UInt8, usage: UInt8) -> Data {
        Data([modifiers, 0, usage, 0, 0, 0, 0, 0])
    }

    /// Left-hand modifier bits of the boot report.
    package static func modifierBit(_ modifier: String) throws -> UInt8 {
        switch modifier {
        case "Control": 0x01
        case "Shift": 0x02
        case "Alt": 0x04
        case "Meta": 0x08
        default:
            throw TrailError(
                code: .inputUnsupported,
                message: "Unsupported TalkBack shortcut modifier on Android.",
                details: [.init(key: "modifier", value: modifier)]
            )
        }
    }

    /// HID keyboard usages (USB HID Usage Tables, page 0x07).
    package static func usage(_ key: String) throws -> UInt8 {
        switch key {
        case "Enter": 0x28
        case "Backspace": 0x2A
        case " ": 0x2C
        case "ArrowRight": 0x4F
        case "ArrowLeft": 0x50
        case "ArrowDown": 0x51
        case "ArrowUp": 0x52
        default:
            throw TrailError(
                code: .inputUnsupported,
                message: "Unsupported TalkBack shortcut key on Android.",
                details: [.init(key: "key", value: key)]
            )
        }
    }
}
