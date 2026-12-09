import Foundation
import TrailClient

/// How a device list reads the daemon's `displayState`: the order band, the trailing indicator
/// and the state's name (a String Catalog key the app carries, `device.display_state.<state>`).
/// The mobile app reads it from here; Trail Desktop still keeps its own copy over its own enum
/// (`DesktopDeviceDisplayState`, `DesktopDevice.listTier`), to fold into this one.
public extension DeviceDisplayState {
    /// A passing phase: the list shows a spinner and the row keeps its place.
    var isTransition: Bool {
        switch self {
        case .starting, .stopping, .opening, .reconnecting: true
        case .off, .disconnected, .inUseByOtherTrail, .needsAttention, .connected, .on, .inUse, .failed: false
        }
    }

    /// The list's order band, stable inside each band: 0 this Trail is on the device (on, in use,
    /// opening, reconnecting, failed), 1 free to use or held by another Trail or needing attention,
    /// 2 a virtual device off or in transition, 3 unavailable.
    func listTier(isAvailable: Bool) -> Int {
        guard isAvailable else { return 3 }
        switch self {
        case .on, .inUse, .opening, .reconnecting, .failed: return 0
        case .connected, .inUseByOtherTrail, .needsAttention: return 1
        case .off, .starting, .stopping: return 2
        case .disconnected: return 3
        }
    }

    /// The row's trailing column: a spinner in a transition, a symbol for what the order and the
    /// group do not say. `route` is the one a physical device is connected by; nil for a virtual one.
    func rowIndicator(route: DeviceSurfaceRoute?) -> DeviceRowIndicator? {
        if isTransition { return .busy }
        switch self {
        case .inUseByOtherTrail: return .symbol("person.2.fill")
        case .needsAttention, .failed: return .symbol("exclamationmark.triangle.fill")
        // A physical device shows the route it is connected by, free to use or in use.
        case .connected, .inUse: return route.map { .symbol($0 == .network ? "wifi" : "cable.connector") }
        case .starting, .stopping, .off, .disconnected, .on, .opening, .reconnecting: return nil
        }
    }

    var localizationKey: LocalizedStringResource {
        switch self {
        case .starting: "device.display_state.starting"
        case .stopping: "device.display_state.stopping"
        case .off: "device.display_state.off"
        case .disconnected: "device.display_state.disconnected"
        case .inUseByOtherTrail: "device.display_state.in_use_by_other_trail"
        case .needsAttention: "device.display_state.needs_attention"
        case .connected: "device.display_state.connected"
        case .on: "device.display_state.on"
        case .opening: "device.display_state.opening"
        case .inUse: "device.display_state.in_use"
        case .reconnecting: "device.display_state.reconnecting"
        case .failed: "device.display_state.failed"
        }
    }
}
