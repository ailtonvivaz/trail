import Foundation

/// What a cable event reads of a device: the Desktop's and the phone's own device models both
/// answer it, so the rules below live once.
public protocol CableTrackedDevice {
    var id: String { get }
    /// A physical device (iOS or Android); a simulator or emulator has no cable.
    var isPhysicalDevice: Bool { get }
    /// The USB route is among the device's transports.
    var hasUSBRoute: Bool { get }
    /// The Wi-Fi (network) route is among the device's transports.
    var hasNetworkRoute: Bool { get }
}

/// A physical device's USB route appearing or disappearing, derived from two catalog snapshots
/// of the same device. The catalog arrives by push, so the change is known the moment it happens.
///
/// Rules: only a physical device (iOS or Android) has a cable event; a simulator or emulator never
/// does. Only a device present in BOTH snapshots counts: the first snapshot (app start) and a
/// device that appears or disappears as a whole are not cable events (the sidebar already shows
/// them). The cable counts as connected when USB joins the transports, disconnected when it
/// leaves; a disconnect while the network route remains continues over Wi-Fi.
public struct DeviceCableEvent: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case connected
        /// `continuesOverWifi`: the Wi-Fi route is still there after the cable left.
        case disconnected(continuesOverWifi: Bool)
    }

    public let deviceID: String
    public let kind: Kind

    public init(deviceID: String, kind: Kind) {
        self.deviceID = deviceID
        self.kind = kind
    }

    /// The event between two snapshots of one device; nil when the cable did not change.
    public static func between<Device: CableTrackedDevice>(previous: Device, current: Device) -> DeviceCableEvent? {
        guard previous.id == current.id, current.isPhysicalDevice, previous.isPhysicalDevice else { return nil }
        let hadCable = previous.hasUSBRoute
        let hasCable = current.hasUSBRoute
        guard hadCable != hasCable else { return nil }
        return DeviceCableEvent(
            deviceID: current.id,
            kind: hasCable ? .connected : .disconnected(continuesOverWifi: current.hasNetworkRoute)
        )
    }

    /// Every cable event between two catalog snapshots, in the new catalog's order. An empty
    /// `previous` is the first snapshot: it never produces events.
    public static func events<Device: CableTrackedDevice>(previous: [Device], current: [Device]) -> [DeviceCableEvent] {
        guard !previous.isEmpty else { return [] }
        let before = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        return current.compactMap { device in
            before[device.id].flatMap { between(previous: $0, current: device) }
        }
    }
}
