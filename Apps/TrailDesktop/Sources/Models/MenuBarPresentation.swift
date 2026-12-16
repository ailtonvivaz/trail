import Foundation

/// What Trail's menu bar item shows, from the app's own state (`DesktopAppState`): no state of its
/// own, so the menu and the main window never disagree. The operability phase wins where it says
/// more than the daemon state: a scheduled retry (the daemon may still read running while its
/// catalog times out).
struct MenuBarPresentation {
    enum Icon: Equatable {
        /// Trail is ready.
        case ready
        /// Trail starts or reconnects: the item's disabled look.
        case dimmed
        /// Trail failed: the signpost with its warning badge.
        case failed
        /// Quit Trail is stopping it: dimmed and pulsing until the app quits.
        case quitting

        var symbolName: String {
            self == .failed ? "trail.signpost.badge.exclamationmark" : "trail.signpost"
        }
    }

    struct Device: Identifiable, Equatable {
        let id: String
        let name: String
        let runtime: String?
        let systemImage: String
        let state: DesktopDeviceState
        let isDetached: Bool

        /// Booting or shutting down: shown, nothing to do until it settles.
        var isTransitioning: Bool { state == .transitioning }
        var canStart: Bool { state == .stopped }
    }

    let icon: Icon
    /// Trail's state, only when it is not ready (the icon already says "ready").
    let status: LocalizedStringResource?
    /// The devices Quit Trail waits for, under the status line while it shuts them down.
    let shuttingDownDeviceNames: [String]
    /// Started (or settling) devices first, the rest in "Other Devices"; both empty while Trail
    /// is not ready, when the devices are unknown.
    let startedDevices: [Device]
    let otherDevices: [Device]
    let showsDevices: Bool
    /// Quit Trail runs: nothing else to do from the menu.
    var isQuitting: Bool { icon == .quitting }
    /// A newer Trail owns the daemon: its version and place go under the status line, and the menu
    /// offers "Update Trail…" and "Try Again" (no devices, no Reconnect).
    let newerTrail: NewerTrailInfo?
    /// "Reconnect", before Quit Trail, while Trail failed or waits for a retry.
    let offersReconnect: Bool
    /// While the first-launch onboarding is not finished (and Trail is not on its way out), the menu
    /// is only "Continue Setup…" and "Quit Trail Completely…" (B14).
    let offersContinueSetup: Bool

    init(
        daemon: DaemonPresentationState,
        phase: DesktopRuntimeOperabilityPhase,
        quitting: Bool = false,
        shuttingDownDevices: Bool = false,
        shuttingDownDeviceNames: [String] = [],
        devices: [DesktopDevice],
        detachedDeviceIDs: Set<String>,
        onboardingCompleted: Bool = true
    ) {
        self.shuttingDownDeviceNames = quitting && shuttingDownDevices ? shuttingDownDeviceNames : []
        let running: Bool
        var newer: NewerTrailInfo?
        if case let .failed(error) = daemon, error.newerTrail != nil, !quitting {
            newer = error.newerTrail
            icon = .failed
            status = "runtime.gate.newer_title"
            offersReconnect = false
            running = false
        } else if quitting {
            icon = .quitting
            status = shuttingDownDevices ? "menubar.quitting.devices" : "menubar.quitting"
            offersReconnect = false
            running = false
        } else if case .retrying = phase {
            icon = .dimmed
            status = "runtime.status.reconnecting"
            offersReconnect = true
            running = false
        } else {
            switch daemon {
            case .running:
                icon = .ready
                status = nil
                offersReconnect = false
                running = true
            case .idle, .starting:
                icon = .dimmed
                status = "runtime.status.checking"
                offersReconnect = false
                running = false
            case .failed:
                icon = .failed
                status = "runtime.status.unavailable"
                offersReconnect = true
                running = false
            }
        }
        newerTrail = newer
        offersContinueSetup = !onboardingCompleted && !quitting
        showsDevices = running
        let rows = running ? devices.map { device in
            Device(
                id: device.id,
                name: device.name,
                runtime: device.runtime,
                systemImage: device.platform.systemImage,
                state: device.state,
                isDetached: detachedDeviceIDs.contains(device.id)
            )
        } : []
        startedDevices = rows.filter { $0.state == .started || $0.state == .transitioning }
        otherDevices = rows.filter { $0.state != .started && $0.state != .transitioning }
    }
}
