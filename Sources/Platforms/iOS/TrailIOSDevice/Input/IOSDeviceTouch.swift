import Foundation
import TrailRuntime

/// One edge of the single finger on the iPhone's main touchscreen.
public enum IOSDeviceTouchPhase: Int32, Sendable, Hashable {
    case down = 0
    case move = 1
    case up = 2
    /// Releases the contact at its last sent point.
    case cancel = 3
}

/// One contact in a multi-touch HID frame (report 0x09, up to 5 contacts in 0...65535 portrait panel units).
public struct IOSDeviceTouchContact: Sendable, Hashable {
    public let id: UInt8
    public let touching: Bool
    public let point: IOSDevicePanelPoint

    public init(id: UInt8, touching: Bool, point: IOSDevicePanelPoint) {
        self.id = id
        self.touching = touching
        self.point = point
    }
}

/// One sample of a contact on Indigo's digitizer. There is no cancel: a contact is released with `end` at its
/// last point.
public enum IOSDeviceDigitizerPhase: Int32, Sendable, Hashable {
    case start = 0
    case move = 1
    case end = 2
}

/// The screen edge an Indigo digitizer contact is marked with (one per contact, unlike the Simulator's bit
/// mask). With an edge the contact is a system edge gesture (from the bottom: Home, or held, the App Switcher;
/// from the top: Notification Center on the left, Control Center on the right); without one it is a plain touch.
/// Seen on iOS 27.3: the flag makes the gesture, not the position.
public enum IOSDeviceScreenEdge: Int32, Sendable, Hashable {
    case none = 0
    case top = 1
    case left = 2
    case bottom = 3
    case right = 4

    /// The one edge Indigo is told about for a contact starting on `edges`: in a corner, bottom, then top, then
    /// the sides (the system gestures live on the bottom and the top).
    public init(_ edges: ScreenEdges) {
        if edges.contains(.bottom) {
            self = .bottom
        } else if edges.contains(.top) {
            self = .top
        } else if edges.contains(.left) {
            self = .left
        } else if edges.contains(.right) {
            self = .right
        } else {
            self = .none
        }
    }
}

/// A point of the touchscreen in the HID panel units, 0...65535 on each axis, in the portrait panel
/// space (the panel's own orientation, not the UI's).
public struct IOSDevicePanelPoint: Sendable, Hashable {
    public static let maximum: UInt16 = .max

    public let x: UInt16
    public let y: UInt16

    public init(x: UInt16, y: UInt16) {
        self.x = x
        self.y = y
    }

    /// The panel point of an upright normalized one, assuming the UI is in portrait (identity).
    // TODO: rotate by the UI orientation before scaling (DeviceControl's MirrorGeometry.swift shows
    // the conversion); until the orientation capability lands, a landscape UI maps wrong.
    public init(normalized point: NormalizedPoint) {
        func unit(_ value: Double) -> UInt16 {
            UInt16((min(max(value, 0), 1) * Double(Self.maximum)).rounded())
        }
        self.init(x: unit(point.x), y: unit(point.y))
    }
}

/// Why a touch send did not succeed.
public enum IOSDeviceInputFailure: Error, Sendable, Hashable {
    /// The HID service link dropped while the tunnel is alive (or the library did not prove the tunnel either way): the
    /// report was not delivered. The Session goes on.
    case unavailable(String)
    /// The generation's tunnel is gone (the library's `tunnel: "lost"`, or a closed generation): the Session is retired.
    case tunnelLost(String)
    /// No acknowledgement in time: the report may have been written, the outcome is unknown.
    case timeout(String)
    /// Refused locally before any write (a move without a finger down, an unknown phase): nothing was sent.
    case rejected(String)
    case other(String)

    public var message: String {
        switch self {
        case let .unavailable(message), let .tunnelLost(message), let .timeout(message), let .rejected(message),
             let .other(message):
            message
        }
    }
}

extension IOSDeviceGenerationJSON {
    private struct TouchReply: Decodable {
        struct ErrorBody: Decodable {
            let kind: String
            let message: String
            /// `"alive"` | `"lost"` when the library proved the tunnel after dropping a link; `lost` beats the kind.
            let tunnel: String?
        }

        let ok: Bool
        let error: ErrorBody?
    }

    /// The answer of one touch send: returns when the HID send completed, throws `IOSDeviceInputFailure`.
    public static func decodeTouchAck(_ data: Data) throws {
        let reply: TouchReply
        do {
            reply = try JSONDecoder().decode(TouchReply.self, from: data)
        } catch {
            throw IOSDeviceInputFailure.other("The touch reply could not be read.")
        }
        guard !reply.ok else { return }
        let message = reply.error?.message ?? "The touch was not confirmed."
        if reply.error?.tunnel == "lost" { throw IOSDeviceInputFailure.tunnelLost(message) }
        switch reply.error?.kind {
        case "unavailable": throw IOSDeviceInputFailure.unavailable(message)
        case "timeout": throw IOSDeviceInputFailure.timeout(message)
        case "rejected": throw IOSDeviceInputFailure.rejected(message)
        default: throw IOSDeviceInputFailure.other(message)
        }
    }
}
