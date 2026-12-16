import AppKit
import AVFoundation
import Foundation
import TrailAppUI
import TrailClient
import TrailMirror

/// The shared canvas (`DeviceControls`, `DeviceSurfaceOverlay`) drives the Desktop's workspace
/// through this seam.
extension DeviceWorkspaceController: DeviceCanvasModel {
    /// The saved capture's toast when there is one, else the cable notice: one toast at a time in the canvas.
    /// A Scenario that just ended comes first: it is what the person waits for.
    var canvasToast: CanvasToast? { scenarioToast ?? captureToast() ?? cableNotices.toast }

    /// How the Scenario that ran on this device ended, whoever started it.
    private var scenarioToast: CanvasToast? {
        guard let run = presence.finishedScenario else { return nil }
        let (symbol, title): (String, LocalizedStringResource) = switch run.verdict {
        case "passed": ("checkmark.circle", "scenario.toast.passed")
        case "cancelled": ("stop.circle", "scenario.toast.stopped")
        default: ("xmark.circle", "scenario.toast.failed")
        }
        return CanvasToast(
            id: "scenario-\(run.id)",
            leading: .symbol(symbol),
            title: title,
            // A failure waits to be read: its Scenario's window is hidden while it runs.
            lifetime: run.verdict == "failed" ? nil : .seconds(6),
            button: (title: "scenario.toast.view", perform: { [weak self] in
                self?.presence.dismissFinishedScenario()
                self?.openScenarioRun(run)
            }),
            dismiss: { [weak self] in self?.presence.dismissFinishedScenario() }
        )
    }

    var canvasDevice: CanvasDevice {
        CanvasDevice(
            id: device.id,
            name: device.name,
            platform: device.platform == .android ? .android : .ios,
            isPhysical: device.isPhysical
        )
    }

    /// Reads the observable members it builds from, so a view that reads it follows each of them.
    var controls: DeviceControlsState {
        DeviceControlsState(
            acceptsInput: acceptsInput,
            canRotate: canRotate,
            foldability: foldability,
            supportedPoses: supportedPoses,
            physicalOrientation: fold?.physicalOrientation,
            screenShowsWide: screenShowsWide,
            hingeAngle: hingeDriveAngle ?? fold?.hingeAngleDegrees ?? (fold?.panel == .cover ? 0 : 180),
            inputBlockers: inputBlockers
        )
    }

    // MARK: - Mirror

    /// The Desktop always streams from its own Mac.
    var canvasStream: MirrorStreamSession? { stream }
    /// Every workspace runs a driver; a device that does not fold keeps its 3D mirror idle.
    var canvasFoldDriver: FoldDeviceDriver? { foldDriver }
    var screenGeometry: MirrorScreenGeometry? { geometry }
    /// The vision simulation chosen in the Accessibility tools, for every mirror.
    var screenEffect: VisualAccessibilityEffect { VisualAccessibilityFilterState.shared.effect }

    func perform(_ action: DeviceCanvasAction) {
        switch action {
        case .home: home()
        case .back: back()
        case .appSwitcher: appSwitcher()
        case .rotate(let clockwise): rotateDevice(clockwise: clockwise)
        case .setRotationAutomatic(let automatic): rotationLock.setAutomatic(automatic)
        case .setPose(let pose): setPose(pose)
        case .driveHinge(let degrees): driveHinge(to: degrees)
        case .endHingeDrive: endHingeDrive()
        case .surface(let action): perform(action)
        }
    }

    private func perform(_ action: DeviceSurfaceAction) {
        switch action {
        case .start: startDevice()
        case .retry: retry()
        case .takeOver: takeOverDevice()
        case .use: useDevice()
        case .stopUsing: requestStopUsing()
        // The Desktop's own stream takes the screen back by opening again.
        case .showScreen, .retryMirror: stream.retry()
        case .reopenThroughTrail: reopenThroughTrail()
        case .requestCameraAccess:
            let stream = self.stream
            Task { @MainActor in
                _ = await AVCaptureDevice.requestAccess(for: .video)
                stream.retry()
            }
        case .openCameraSettings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: - Surface

    var surfaceInput: DeviceSurfaceInput {
        DeviceSurfaceInput(
            power: surfacePower,
            showsCachedFrame: foldMirror.showsCachedFrame,
            cachedFrameIsOverdue: foldMirror.cachedFrameIsOverdue,
            isTakingOver: isTakingOver,
            holder: foreignHolder.map(DeviceSurfaceHolder.init),
            physicalGuidance: DesktopPhysicalDeviceGuidance(device: device)?.surfaceGuidance,
            mirror: surfaceMirror
        )
    }

    var surfaceContext: DeviceSurfaceContext {
        DeviceSurfaceContext(
            failedPowerAction: failedPowerAction.map { action -> DeviceSurfaceContext.PowerAction in
                switch action {
                case .start: .start
                case .stop: .stop
                case .restart: .restart
                }
            },
            failureDetail: surfaceWorkspaceError?.localizationKey,
            mirrorFailureDetail: surfaceMirrorError?.localizationKey,
            physicalGuidance: DesktopPhysicalDeviceGuidance(device: device),
            // The holder the ladder names: the one opening reported, else the daemon's usage.
            holderWorktree: (foreignHolder ?? device.holder)?.executable.flatMap(DesktopWorktree.name(ofExecutable:)),
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path,
            reconnectRoute: surfaceReconnectRoute
        )
    }

    private var isProbing: Bool {
        if case .probing = state { return true }
        return false
    }

    private var surfacePower: DeviceSurfaceInput.Power {
        if isBeingDeleted { return .deleting }
        // Booting (the daemon lists the device as transitioning): the stream is refused with
        // `device_not_ready: transitioning` until it is up and retries, which read "Reconnecting…" for the
        // whole boot. It is not a lost connection: say "Starting…".
        if device.displayState == .starting, case .reconnecting = stream.state, isReady || isProbing {
            return .starting
        }
        return switch state {
        case .idle: .idle
        case .stopped: .stopped
        case .notInUse: .notInUse(surfaceUsage)
        case .starting: .starting
        case .stopping: .stopping
        case .restarting: .restarting
        case let .failed(error): .failed(error.surfaceFailure)
        case .probing: .probing
        case let .inputUnavailable(error): .inputUnavailable(error.surfaceFailure)
        case .ready: .ready
        }
    }

    /// What a physical device not in use says: nothing opens until the user clicks Use, so the
    /// notice follows the daemon's `usage` (pushed with the devices topic).
    private var surfaceUsage: DeviceSurfaceUsage {
        let state: DeviceSurfaceUsage.State = switch device.usage?.state ?? .free {
        case .free: .free
        case .opening: .opening
        case .inUse: .inUse
        case .reconnecting: .reconnecting
        case .failed: .failed
        }
        let onWifi = device.activeTransport == .network
            || (device.activeTransport == nil && !device.transports.contains(.usb) && device.isOnWifi)
        return DeviceSurfaceUsage(
            state: state,
            failureCode: device.usage?.failureCode,
            failureReason: device.usage?.failureReason,
            isRequestingUse: isRequestingUse,
            holder: device.holder.map(DeviceSurfaceHolder.init),
            // Gone with no route that comes back by itself (the daemon's displayState says so).
            disconnectedGuidance: device.displayState == .disconnected
                ? DesktopPhysicalDeviceGuidance(device: device)?.surfaceGuidance
                : nil,
            route: onWifi ? .network : .usb
        )
    }

    private var surfaceMirror: DeviceSurfaceInput.Mirror {
        switch stream.state {
        case let .reconnecting(attempt): .reconnecting(attempt: attempt)
        case let .failed(failure): .failed(PresentationError.map(failure).surfaceFailure)
        case .closed: .closed
        case .idle, .connecting, .waitingForKeyframe, .ready, .suspended: .connecting
        }
    }

    /// The failure behind a notice of the ladder, for its Details and Copy (`DesktopCanvasSlots`):
    /// the workspace's for a failed open or unavailable input, the stream's for a lost mirror.
    func surfaceError(for surface: DeviceSurface) -> PresentationError? {
        switch surface {
        case .workspaceFailed, .inputUnavailable: surfaceWorkspaceError
        case .mirrorLost: surfaceMirrorError
        default: nil
        }
    }

    private var surfaceWorkspaceError: PresentationError? {
        switch state {
        case let .failed(error), let .inputUnavailable(error): error
        default: nil
        }
    }

    private var surfaceMirrorError: PresentationError? {
        if case let .failed(failure) = stream.state { PresentationError.map(failure) } else { nil }
    }

    /// The route the device is reached by now; a Wi-Fi route merely listed (an mDNS entry left
    /// offline) is not one to name.
    private var surfaceReconnectRoute: DeviceSurfaceRoute? {
        guard device.isPhysical else { return nil }
        switch device.activeTransport {
        case .usb: return .usb
        case .network: return .network
        case nil: return nil
        }
    }
}

private extension PresentationError {
    var surfaceFailure: DeviceSurfaceFailure {
        DeviceSurfaceFailure(
            token: id.uuidString,
            retryable: retryable,
            needsTrailBoot: needsTrailBoot,
            mediaSessionTaken: mediaSessionTaken,
            cameraPermissionRequired: cameraPermissionRequired,
            cameraPermissionDenied: cameraPermissionDenied
        )
    }
}

private extension DeviceSurfaceHolder {
    init(_ holder: TrailDeviceHolder) {
        self.init(executable: holder.executable, dataHome: holder.dataHome)
    }
}
