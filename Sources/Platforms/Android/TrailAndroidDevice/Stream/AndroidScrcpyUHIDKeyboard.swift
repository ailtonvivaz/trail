import Foundation
import TrailAndroidShared
import TrailRuntime

/// A keyboard Trail plugs into a physical device through scrcpy's UHID messages, for the screen
/// reader's shortcuts.
///
/// TalkBack only hears keys that pass through the accessibility input filter. Keys injected with
/// `InputManager.injectInputEvent` (scrcpy's INJECT_KEYCODE, `adb shell input`) skip it; a UHID
/// device is a kernel input device, read by `InputReader` like a USB keyboard, so its keys reach
/// TalkBack (measured on a moto g54, TalkBack 17.1). The device lives as long as the
/// scrcpy control socket that created it.
enum AndroidScrcpyUHIDKeyboard {
    static let id: UInt16 = 1
    static let name = "Trail keyboard"

    /// The USB HID boot keyboard: one modifier byte, one reserved byte, six key usages (the same
    /// descriptor scrcpy's own client uses for `--keyboard=uhid`).
    static let reportDescriptor = Data([
        0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00,
        0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02, 0x95, 0x01, 0x75, 0x08, 0x81, 0x01,
        0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x95, 0x05, 0x75, 0x01, 0x91, 0x02, 0x95, 0x01,
        0x75, 0x03, 0x91, 0x01, 0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x15, 0x00, 0x25, 0x65,
        0x75, 0x08, 0x95, 0x06, 0x81, 0x00, 0xC0,
    ])

    /// Time for `InputReader` to add a new keyboard before its first key counts.
    static let settleNanoseconds: UInt64 = 1_000_000_000
    /// Gap between reports: each is one kernel event batch, read in order.
    static let reportGapNanoseconds: UInt64 = 30_000_000

    static var create: AndroidScrcpyControlMessage {
        .uhidCreate(id: id, vendorID: 0, productID: 0, name: name, reportDescriptor: reportDescriptor)
    }

    /// The reports of one chord: modifiers down, the key with them, the key up, everything up.
    static func reports(for shortcut: AndroidTalkBackShortcut) throws -> [Data] {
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

    static func report(modifiers: UInt8, usage: UInt8) -> Data {
        Data([modifiers, 0, usage, 0, 0, 0, 0, 0])
    }

    /// Left-hand modifier bits of the boot report.
    static func modifierBit(_ modifier: String) throws -> UInt8 {
        switch modifier {
        case "Control": 0x01
        case "Shift": 0x02
        case "Alt": 0x04
        case "Meta": 0x08
        default:
            throw TrailError(
                code: .inputUnsupported,
                message: "Unsupported TalkBack shortcut modifier on physical Android.",
                details: [.init(key: "modifier", value: modifier)]
            )
        }
    }

    /// HID keyboard usages (USB HID Usage Tables, page 0x07).
    static func usage(_ key: String) throws -> UInt8 {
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
                message: "Unsupported TalkBack shortcut key on physical Android.",
                details: [.init(key: "key", value: key)]
            )
        }
    }
}

/// Which scrcpy control connection already has Trail's keyboard. A new connection (the mirror
/// restarted) has none, so the keyboard is created again on first use.
actor AndroidScrcpyUHIDKeyboardChannels {
    private var channelWithKeyboard: UInt64?
    private var creating: (channel: UInt64, task: Task<Void, any Error>)?

    /// Runs `create` once per channel; concurrent shortcuts on a new channel wait for the same
    /// creation instead of plugging two keyboards. A failed creation is tried again next time.
    func ensureKeyboard(on channel: UInt64, create: @escaping @Sendable () async throws -> Void) async throws {
        if channelWithKeyboard == channel { return }
        if let creating, creating.channel == channel {
            try await creating.task.value
            return
        }
        let task = Task { try await create() }
        creating = (channel, task)
        defer { if creating?.channel == channel { creating = nil } }
        try await task.value
        channelWithKeyboard = channel
    }
}
