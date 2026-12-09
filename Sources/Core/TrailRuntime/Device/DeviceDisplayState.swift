/// The state a surface shows for a device, derived once here from the device's axes (observed
/// state, presence, diagnostic, holder, use). The daemon sends it ready in the catalog and no
/// client recomputes it.
public enum DeviceDisplayState: String, Codable, Sendable, CaseIterable {
    /// A virtual device that is booting.
    case starting
    /// A virtual device that is shutting down.
    case stopping
    /// A virtual device that is shut down.
    case off
    /// A remembered physical device the host does not reach right now.
    case disconnected
    /// Another Trail on this Mac holds the device.
    case inUseByOtherTrail
    /// A connected physical device that carries a diagnostic (untrusted, locked, Developer Mode off…).
    case needsAttention
    /// A connected physical device, free to use.
    case connected
    /// A running virtual device, free.
    case on
    /// The user asked to use the device and its Session is opening.
    case opening
    /// The user asked to use the device and its Session is ready.
    case inUse
    /// The user asked to use the device and Trail is getting its Session back (network dropped
    /// while on Wi-Fi, a Session lost while the device stays connected). A device last on the cable
    /// alone that goes away is `disconnected`.
    case reconnecting
    /// The user asked to use the device and its Session cannot open (`DeviceUsage.failureCode`).
    case failed

    /// First rule that holds wins, in the order of the design's precedence table.
    ///
    /// `isStopping` tells a transitioning virtual device that is going down from one that is
    /// coming up; the descriptor itself only knows it is `transitioning`. `usage` is the device's
    /// use axis; `nil` reads as free.
    public static func derive(
        _ device: DeviceDescriptor,
        heldByAnotherTrail: Bool,
        isStopping: Bool = false,
        usage: DeviceUsage? = nil
    ) -> DeviceDisplayState {
        if device.environment != .physical {
            switch device.observedState {
            case .transitioning:
                return isStopping ? .stopping : .starting
            case .stopped:
                return .off
            case .started, .unavailable, .unknown:
                break
            }
        } else if device.presence == .disconnected {
            // Reconnecting only while a route can come back by itself: a Wi-Fi route was listed
            // when the device was last seen (even behind an active cable). A device that was on the
            // cable alone comes back only when it is plugged in again, so it shows as disconnected
            // (the use request stays and resumes on the plug).
            // A denied Local Network does not come back by itself either: only the user allowing it does.
            let deniedLocalNetwork = device.diagnostic?.code == PhysicalDeviceDiagnostic.localNetworkDenied.rawValue
            let wirelessMayReturn = device.lastHadWirelessRoute && !deniedLocalNetwork
            return usage?.requested == true && wirelessMayReturn ? .reconnecting : .disconnected
        }
        if heldByAnotherTrail {
            return .inUseByOtherTrail
        }
        if device.environment == .physical,
           device.diagnostic != nil || device.observedState != .started
        {
            return .needsAttention
        }
        switch usage?.state ?? .free {
        case .opening: return .opening
        case .reconnecting: return .reconnecting
        case .inUse: return .inUse
        case .failed: return .failed
        case .free: break
        }
        return device.environment == .physical ? .connected : .on
    }
}
