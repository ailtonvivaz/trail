import Foundation
import TrailMirror

enum DaemonPresentationState: Hashable, Sendable {
    case idle
    case starting
    case running(DesktopDaemonIdentity)
    case failed(PresentationError)
}

enum DeviceCatalogState: Hashable, Sendable {
    case idle
    case loading
    case loaded
    case failed(PresentationError)
}

enum DeviceWorkspaceState: Hashable, Sendable {
    case idle
    case stopped
    /// A physical device the Mac reaches that this Trail does not use: nothing is open (no stream,
    /// probe or observation) until the user clicks Use. What the canvas shows follows `usage`.
    case notInUse
    case starting
    case stopping
    /// The device reboots: its Session is gone until the new boot is ready.
    case restarting
    /// The live screen is shown; input and inspection wait for the Session's Runner.
    case probing
    /// The live screen keeps streaming, but input and inspection could not become ready.
    case inputUnavailable(PresentationError)
    case ready(DesktopDeviceProbe)
    case failed(PresentationError)
}

enum OperationPresentationState: Hashable, Sendable {
    case idle
    case running
    case succeeded
    case failed(PresentationError)
}

enum DeviceSelectionPolicy {
    static func reconcile(
        currentID: String?,
        devices: [DesktopDevice]
    ) -> String? {
        if let currentID, devices.contains(where: { $0.id == currentID }) {
            return currentID
        }
        // The first started device in the list's order: a device another Trail drives opens as
        // "in use" with Take Over, never taken (device ownership). A physical device the Mac
        // does not reach is never picked on its own.
        // Walks the sidebar's order (`DeviceListOrdering`) and prefers the band this Trail is on (tier 0):
        // a connected, free physical device counts as started but is only a "Use" card, so a simulator
        // that is on wins over it.
        let ordered = DeviceListOrdering.sorted(devices)
        return (ordered.first(where: { $0.listTier == 0 })
            ?? ordered.first(where: { $0.isStarted && $0.presence != .disconnected }))?.id
    }
}

/// A Forget waiting for the person's confirmation.
struct DeviceForgetRequest: Hashable, Sendable {
    /// The surface that asked; only it presents the dialog.
    enum Origin: Hashable, Sendable {
        case sidebar
        case inspector
    }

    let deviceID: String
    let origin: Origin
}

/// A Delete Device waiting for the person's confirmation. Only the sidebar asks.
struct DeviceDeleteRequest: Hashable, Sendable {
    let deviceID: String
    /// The device was on when asked: the dialog says Trail shuts it down first.
    let isOn: Bool
    var isInstance = false
}

/// A Stop Using waiting for the person's confirmation: asked only when an agent or the CLI also
/// uses the device, since stopping interrupts what it is doing.
struct DeviceStopUsingRequest: Hashable, Sendable {
    /// The surface that asked; only it presents the dialog.
    enum Origin: Hashable, Sendable {
        case sidebar
        case inspector
        case canvas
    }

    let deviceID: String
    let origin: Origin
}
