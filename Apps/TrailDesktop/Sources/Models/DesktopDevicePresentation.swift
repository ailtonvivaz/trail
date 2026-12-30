import Foundation
import TrailMirror

extension DesktopDevice {
    var family: DeviceFamily { DeviceFamily(hardwareModel: hardwareModel, deviceName: name) }

    var artworkSymbol: String {
        family.systemImage(on: platform == .android ? .android : .ios)
    }

    /// Whether the device sits in the sidebar's "Available" group: everything but a physical
    /// device the Mac does not reach, one on a system Trail does not support, and a virtual one
    /// that lacks its runtime or system image.
    var isAvailable: Bool {
        if displayState == .disconnected { return false }
        if isPhysical, PhysicalDeviceGuidance.keepsDeviceUnavailable(diagnosticCode: diagnosticCode) { return false }
        return isPhysical || state != .unavailable
    }

    /// The sidebar's order band, stable inside each band: 0 this Trail is on the device (on, in
    /// use, opening, reconnecting, failed), 1 free to use or held by another Trail or needing
    /// attention, 2 a virtual device off or in transition, 3 unavailable (disconnected). A row
    /// changes band only by the user's action or by presence, never by a passing phase (a start
    /// or stop keeps its place until it lands).
    var listTier: Int {
        guard isAvailable else { return 3 }
        switch displayState {
        case .on, .inUse, .opening, .reconnecting, .failed: return 0
        case .connected, .inUseByOtherTrail, .needsAttention: return 1
        case .off, .starting, .stopping: return 2
        case .disconnected: return 3
        }
    }

    /// The artwork is lit: this Trail is on the device.
    var lightsArtwork: Bool { listTier == 0 }

    /// A physical device opens its Session only when the user asks to use it; a virtual one is
    /// opened by powering it on.
    var opensOnDemand: Bool { isPhysical }

    /// This Trail has the physical device open (mirror, input and inspection may run).
    var isInUse: Bool { usage?.state == .inUse }

    /// Whether the Desktop may open the stream, probe and observations: a virtual device that is
    /// on, or a physical one in use. A physical device never opens before the user's Use.
    var allowsWorkspaceSession: Bool {
        if let appInstance { return appInstance.state == .ready }
        return opensOnDemand ? isInUse : true
    }

    /// Use is offered on a connected physical device that is free (or failed: Try Again).
    var canUse: Bool {
        guard isPhysical, presence != .disconnected, holder == nil else { return false }
        switch usage?.state ?? .free {
        case .free, .failed: return true
        case .opening, .inUse, .reconnecting: return false
        }
    }

    /// Stop Using is offered once Trail was asked to use the physical device.
    var canStopUsing: Bool {
        guard isPhysical else { return false }
        switch usage?.state ?? .free {
        case .free: return false
        case .opening, .inUse, .reconnecting, .failed: return true
        }
    }

    /// An agent (MCP) or a CLI with an operation in progress also holds the device: Stop Using
    /// interrupts what it is doing, so the Desktop asks first. A CLI command that already ended and
    /// other Desktop windows never ask (the rule is `DeviceUsageClient.interruptsWhenUseStops`, shared with the CLI).
    var hasAgentOrCLIClient: Bool {
        (usage?.clients ?? []).contains(where: \.interruptsWhenUseStops)
    }

    /// Only a known physical device the Mac does not reach, and Trail was not asked to use, can be
    /// forgotten (device states E2/E4).
    var canForget: Bool {
        isPhysical && isKnown && presence == .disconnected && usage?.requested != true
    }

    /// The sidebar's Start: a virtual device that is off. A physical device opens on Use instead.
    var canPowerOn: Bool {
        !isInstance && !isPhysical && isAvailable && displayState == .off
    }

    /// The sidebar's Shut Down: a virtual device that is on.
    var canPowerOff: Bool {
        !isInstance && !isPhysical && displayState == .on
    }

    /// Delete removes a virtual device from the Mac (simulator or AVD). A device that is on is shut
    /// down first (the confirmation says so); one another Trail holds, one in transition and one
    /// without its runtime or system image are not offered.
    var canDelete: Bool {
        if let appInstance { return appInstance.state != .discarding }
        guard !isPhysical, holder == nil, state != .unavailable else { return false }
        switch displayState {
        case .starting, .stopping, .inUseByOtherTrail: return false
        default: return true
        }
    }

    /// What the platform calls the device: the iOS UDID or the Android serial, the part of the
    /// device ID after the namespace ("ios-simulator:<udid>"), percent-decoded.
    var nativeIdentifier: String {
        guard let colon = id.firstIndex(of: ":") else { return id }
        let raw = String(id[id.index(after: colon)...])
        return raw.removingPercentEncoding ?? raw
    }

    /// The OS version alone ("26.2"), for displays that show the platform separately;
    /// falls back to the full runtime name when it has no version. Runtimes built for one device
    /// ("iOS-27-2-iPhone19-4") keep only the OS version.
    var runtimeVersion: String? {
        DeviceRuntimeName.version(runtime)
    }
}

/// How the sidebar lists devices: bands first, the daemon's order inside each.
enum DeviceListOrdering {
    static func sorted(_ devices: [DesktopDevice]) -> [DesktopDevice] {
        devices.enumerated()
            .sorted { lhs, rhs in
                let (left, right) = (lhs.element.listTier, rhs.element.listTier)
                return left == right ? lhs.offset < rhs.offset : left < right
            }
            .map(\.element)
    }

    /// What changes when a row moves: drives the list's move animation.
    static func signature(_ devices: [DesktopDevice]) -> [String] {
        devices.map { "\($0.id):\($0.listTier)" }
    }
}
