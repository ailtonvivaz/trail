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

    /// Time for `InputReader` to add a new keyboard before its first key counts.
    static let settleNanoseconds: UInt64 = 1_000_000_000
    /// Gap between reports: each is one kernel event batch, read in order.
    static let reportGapNanoseconds: UInt64 = 30_000_000

    static var create: AndroidScrcpyControlMessage {
        .uhidCreate(id: id, vendorID: 0, productID: 0, name: name, reportDescriptor: AndroidUHIDKeyboard.reportDescriptor)
    }
}

/// Which scrcpy control connection already has one of Trail's UHID devices (the keyboard or the
/// touch screen). A new connection (the mirror restarted) has none, so the device is created again
/// on first use.
actor AndroidScrcpyUHIDChannels {
    private var channelWithDevice: UInt64?
    private var creating: (channel: UInt64, task: Task<Void, any Error>)?

    /// Runs `create` once per channel; concurrent uses of a new channel wait for the same
    /// creation instead of plugging two devices. A failed creation is tried again next time.
    func ensureDevice(on channel: UInt64, create: @escaping @Sendable () async throws -> Void) async throws {
        if channelWithDevice == channel { return }
        if let creating, creating.channel == channel {
            try await creating.task.value
            return
        }
        let task = Task { try await create() }
        creating = (channel, task)
        defer { if creating?.channel == channel { creating = nil } }
        try await task.value
        channelWithDevice = channel
    }
}
