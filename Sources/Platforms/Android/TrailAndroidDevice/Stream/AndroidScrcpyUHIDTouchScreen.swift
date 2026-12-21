import Foundation
import TrailRuntime

/// A touch screen Trail plugs into a physical device through scrcpy's UHID messages, for the
/// touches the screen reader reads.
///
/// TalkBack's touch exploration only sees touches that pass through the accessibility input
/// filter. Touches injected with `InputManager.injectInputEvent` (scrcpy's INJECT_TOUCH_EVENT) skip
/// it and reach the app; a UHID device is a kernel input device, so its fingers reach TalkBack as a
/// person's do (measured on a moto g54, TalkBack 17.1). The device lives as long as the scrcpy
/// control socket that created it.
enum AndroidScrcpyUHIDTouchScreen {
    static let id: UInt16 = 2
    static let name = "Trail touch screen"
    /// Fingers one report carries: the most a Trail gesture has.
    static let maximumFingers = InteractivePointerEvent.maximumFingerCount
    static let logicalMaximum: UInt16 = 0x7FFF

    /// Time for `InputReader` to add the touch screen before its first finger counts (100 ms was
    /// enough on a moto g54).
    static let settleNanoseconds: UInt64 = 300_000_000
    /// How long a tap's finger stays down.
    static let tapNanoseconds: UInt64 = 50_000_000

    /// A finger on the panel: `x` and `y` are 0...1 in the panel's natural orientation, whatever
    /// the interface's; Android turns them itself.
    struct Finger: Sendable, Hashable {
        let id: UInt8
        let isDown: Bool
        let x: Double
        let y: Double
    }

    static var create: AndroidScrcpyControlMessage {
        .uhidCreate(id: id, vendorID: 0, productID: 0, name: name, reportDescriptor: reportDescriptor)
    }

    /// A HID touch screen: per finger, tip switch, contact identifier, X and Y; then the contact
    /// count. It declares no Contact Count Maximum: the kernel would read that feature from the
    /// device and scrcpy never answers.
    static let reportDescriptor: Data = {
        let finger: [UInt8] = [
            0x05, 0x0D, 0x09, 0x22, 0xA1, 0x02, // Digitizer, Finger, Collection (Logical)
            0x09, 0x42, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x81, 0x02, // Tip Switch
            0x95, 0x07, 0x81, 0x03, // padding
            0x09, 0x51, 0x25, 0x09, 0x75, 0x08, 0x95, 0x01, 0x81, 0x02, // Contact Identifier 0...9
            0x05, 0x01, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x01, // Generic Desktop, 0...32767
            0x09, 0x30, 0x81, 0x02, 0x09, 0x31, 0x81, 0x02, 0xC0, // X, Y, End Collection
        ]
        var descriptor = Data([0x05, 0x0D, 0x09, 0x04, 0xA1, 0x01]) // Digitizer, Touch Screen, Application
        for _ in 0 ..< maximumFingers { descriptor.append(contentsOf: finger) }
        descriptor.append(contentsOf: [
            0x05, 0x0D, 0x09, 0x54, 0x15, 0x00, 0x25, UInt8(maximumFingers), // Contact Count
            0x75, 0x08, 0x95, 0x01, 0x81, 0x02, 0xC0,
        ])
        return descriptor
    }()

    static func report(_ fingers: [Finger]) throws -> Data {
        guard (1 ... maximumFingers).contains(fingers.count) else {
            throw TrailError(code: .invalidArgument, message: "A touch screen report carries 1 through \(maximumFingers) fingers.")
        }
        var data = Data()
        for finger in fingers {
            data.append(finger.isDown ? 1 : 0)
            data.append(finger.id)
            for coordinate in [finger.x, finger.y] {
                let value = UInt16((min(max(coordinate, 0), 1) * Double(logicalMaximum)).rounded())
                data.append(UInt8(value & 0xFF))
                data.append(UInt8(value >> 8))
            }
        }
        data.append(Data(count: (maximumFingers - fingers.count) * 6))
        data.append(UInt8(fingers.count))
        return data
    }
}
