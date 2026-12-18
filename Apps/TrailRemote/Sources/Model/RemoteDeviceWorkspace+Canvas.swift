import Foundation
import TrailAppUI
import TrailClient
import TrailLogging
import TrailMedia
import TrailMirror

/// The shared device canvas (`DeviceCanvas`) draws and drives this client's workspace through this
/// seam, as it does Trail Desktop's: the same shell, mirror, notices, pills and words on both.
/// Without a Mac (DEBUG sample data) there is no stream: the scenario's surface and link stand in
/// for what the Mac would say.
extension RemoteDeviceWorkspace: DeviceCanvasModel {
    var canvasDevice: CanvasDevice {
        CanvasDevice(
            id: device.id.stringValue,
            name: device.name,
            platform: device.platform,
            isPhysical: device.isPhysical,
            runtimeVersion: device.version
        )
    }

    /// The device's session takes input: its Mac answers, it runs (or is in use) for this Trail and
    /// nothing covers it. Touches still go only from the client in control.
    var isReady: Bool {
        guard surfaceOverride == nil, device.isHostUp, device.isActive,
              device.heldByOtherTrail == nil, device.guidance == nil
        else { return false }
        return true
    }

    /// Reads the observable members it builds from, so a view that reads it follows each of them.
    var controls: DeviceControlsState {
        let fold = foldDriver?.fold
        var blockers: [String] = []
        if !isReady { blockers.append("notReady") }
        if link != .live { blockers.append("link") }
        return DeviceControlsState(
            acceptsInput: blockers.isEmpty,
            canRotate: canRotate,
            foldability: foldability,
            supportedPoses: offeredPoses,
            physicalOrientation: fold?.physicalOrientation
                ?? foldDriver?.heldOrientation?.rawValue
                ?? Self.orientation(turns: heldTurns).rawValue,
            screenShowsWide: screenShowsWide,
            hingeAngle: foldDriver?.hingeDriveAngle ?? fold?.hingeAngleDegrees ?? (fold?.panel == .cover ? 0 : 180),
            inputBlockers: blockers
        )
    }

    /// Whether the lit screen shows wider than tall: the panel lit (a foldable) against how the
    /// device is held.
    private var screenShowsWide: Bool {
        let sideways = !heldTurns.isMultiple(of: 2)
        guard folds else { return sideways }
        let inner: Bool = if let panel = foldDriver?.fold?.panel {
            panel == .inner
        } else {
            flatPose != .closed && flatPose != .tent
        }
        return inner != sideways
    }

    /// Whether the device folds, as its Mac reports its screen or shell; sample data keeps its own
    /// families. Nil until the Mac said.
    var foldability: Bool? {
        if isSample { return device.family == .foldable }
        return screenGeometry?.isFoldable ?? deviceFrame.frame?.screenGeometry.isFoldable
    }

    /// The device as the screen shows it live: a virtual device that runs, a physical one in use,
    /// or while watching another Trail's Session so the first frame can land.
    var showsLiveScreen: Bool {
        if watchStream != nil { return true }
        if isSample, device.heldByOtherTrail != nil, pendingAction != .takeOver { return true }
        return switch surfacePower {
        case .ready, .probing, .inputUnavailable: device.heldByOtherTrail == nil
        case .idle, .stopped, .notInUse, .starting, .stopping, .restarting, .deleting, .unavailable, .failed: false
        }
    }

    var canvasStream: MirrorStreamSession? { watchStream ?? stream }
    var canvasFoldDriver: FoldDeviceDriver? { watchStream == nil ? foldDriver : nil }
    var watchedTrailName: String? {
        guard pendingAction != .takeOver, let holder = device.heldByOtherTrail else { return nil }
        return DeviceSurfaceHolder.folderName(holder, home: nil)
    }

    /// A foldable's turn is its 3D mirror's; any other device's is this client's Rotate (sample
    /// foldables have no 3D mirror and turn as a flat device).
    var heldQuarterTurns: Int? {
        if foldDriver != nil, folds { return nil }
        return heldTurns
    }

    /// A physical Android device shows its screen alone, turned as this client holds it.
    var physicalAndroidHeldTurns: Int? {
        guard device.platform == .android, device.isPhysical else { return nil }
        return heldTurns
    }

    /// Sample data has no stream: the scenario's mirror surface or link stands in for it.
    var canvasMirrorIsDown: Bool {
        guard showsLiveScreen else { return false }
        if let stream = canvasStream { return Self.streamIsDown(stream) }
        return mirrorWithoutStream != nil
    }

    func perform(_ action: DeviceCanvasAction) {
        switch action {
        case .home: noteKey(); home()
        case .back: noteKey(); back()
        case .appSwitcher: noteKey(); appSwitcher()
        case .rotate(let clockwise): rotate(clockwise: clockwise)
        case .setRotationAutomatic(let automatic): rotationLock.setAutomatic(automatic)
        case .setPose(let pose): setPose(pose)
        case .driveHinge(let degrees): foldDriver?.driveHinge(to: degrees)
        case .endHingeDrive: foldDriver?.endHingeDrive()
        case .surface(let action): perform(action)
        }
    }


    private func perform(_ action: DeviceSurfaceAction) {
        switch action {
        case .showScreen:
            showScreen()
        case .retryMirror:
            // The stream opens again by itself; without one (sample data) the Mac is tried again.
            if let stream = stream {
                stream.retry()
            } else {
                performSurfaceAction(.retry, device)
            }
        case .start, .retry, .takeOver, .use, .stopUsing, .reopenThroughTrail,
             .requestCameraAccess, .openCameraSettings:
            performSurfaceAction(action, device)
        }
    }

    // MARK: - Surface

    var surfaceInput: DeviceSurfaceInput {
        if let surfaceOverride { return Self.sampleInput(for: surfaceOverride) }
        return DeviceSurfaceInput(
            hostUnreachable: !device.isHostUp,
            power: pendingPower ?? surfacePower,
            isTakingOver: pendingAction == .takeOver,
            holder: surfaceHolder,
            physicalGuidance: device.guidance?.surfaceGuidance,
            mirror: mirrorTrouble ?? .connecting
        )
    }

    var surfaceContext: DeviceSurfaceContext {
        DeviceSurfaceContext(
            physicalGuidance: device.guidance,
            reconnectRoute: surfaceReconnectRoute
        )
    }

    /// The card of an action the Mac has not answered yet (an emulator's restart or shutdown).
    private var pendingPower: DeviceSurfaceInput.Power? {
        guard !device.isPhysical else { return nil }
        switch pendingAction {
        case .restart: return .restarting
        case .shutDown: return .stopping
        default: return nil
        }
    }

    private var surfaceHolder: DeviceSurfaceHolder? {
        device.heldByOtherTrail.map { DeviceSurfaceHolder(dataHome: $0) }
    }

    private var surfacePower: DeviceSurfaceInput.Power {
        if let surfaceOverride { return Self.sampleInput(for: surfaceOverride).power }
        if let physical = device.physical {
            let isDisconnected = device.displayState == .disconnected
            // The Mac reaches the device and cannot use it yet (trust, unlock, an old OS).
            if device.guidance != nil, !isDisconnected {
                return .failed(DeviceSurfaceFailure(token: "guidance", retryable: false))
            }
            if pendingAction == .stopUsing { return .notInUse(stoppingUsage) }
            if device.isActive { return .ready }
            // Nothing opens until its user asks: the card follows the Mac's word on the use.
            let state: DeviceSurfaceUsage.State = switch physical.usage {
            case .free: .free
            case .opening: .opening
            case .inUse: .inUse
            case .reconnecting: .reconnecting
            case .failed: .failed
            }
            return .notInUse(DeviceSurfaceUsage(
                state: state,
                failureCode: physical.failureCode,
                failureReason: physical.failureReason,
                isRequestingUse: isRequestingUse,
                holder: surfaceHolder,
                disconnectedGuidance: isDisconnected ? device.guidance?.surfaceGuidance : nil,
                route: physical.route
            ))
        }
        return switch device.state {
        case .stopped: .stopped
        case .starting: .starting
        case .unavailable: .unavailable
        case .started: .ready
        }
    }

    /// Stop Using sent and not answered yet: the card says so until the Mac lets go.
    private var stoppingUsage: DeviceSurfaceUsage {
        DeviceSurfaceUsage(state: .stopping, holder: surfaceHolder, route: surfaceReconnectRoute ?? .usb)
    }

    /// The route a physical device's mirror comes back over; nil for any other device.
    private var surfaceReconnectRoute: DeviceSurfaceRoute? {
        switch device.physical?.activeTransport {
        case .usb: .usb
        case .network: .network
        case nil: nil
        }
    }

    /// Where the mirror stands without a stream (sample data): the scenario's mirror surface, else
    /// its link; nil while it shows.
    private var mirrorWithoutStream: DeviceSurfaceInput.Mirror? {
        if let surfaceOverride {
            return Self.isMirrorRung(surfaceOverride) ? Self.sampleInput(for: surfaceOverride).mirror : nil
        }
        return mirrorTrouble
    }

    private static func isMirrorRung(_ surface: DeviceSurface) -> Bool {
        switch surface {
        case .connecting, .reconnecting, .mirrorLost, .mirrorTaken: true
        default: false
        }
    }

    /// What the ladder must read to show `surface`, a scenario's surface this client cannot feed
    /// from a Mac (sample data). The mirror's rungs show once the canvas pauses the mirror
    /// (`canvasMirrorIsDown`).
    static func sampleInput(for surface: DeviceSurface) -> DeviceSurfaceInput {
        switch surface {
        case .preparing: return DeviceSurfaceInput(power: .idle)
        case .hostUnreachable: return DeviceSurfaceInput(hostUnreachable: true, power: .ready)
        case .off: return DeviceSurfaceInput(power: .stopped)
        case .starting: return DeviceSurfaceInput(power: .starting)
        case .stopping: return DeviceSurfaceInput(power: .stopping)
        case .restarting: return DeviceSurfaceInput(power: .restarting)
        case .deleting: return DeviceSurfaceInput(power: .deleting)
        case .unavailable: return DeviceSurfaceInput(power: .unavailable)
        case let .workspaceFailed(failure): return DeviceSurfaceInput(power: .failed(failure))
        case let .physicalUnavailable(guidance):
            return DeviceSurfaceInput(
                power: .failed(DeviceSurfaceFailure(token: guidance.token, retryable: false)),
                physicalGuidance: guidance
            )
        case .takingOver: return DeviceSurfaceInput(power: .ready, isTakingOver: true)
        case let .connectedFree(route): return DeviceSurfaceInput(power: .notInUse(DeviceSurfaceUsage(state: .free, route: route)))
        case .usageOpening: return DeviceSurfaceInput(power: .notInUse(DeviceSurfaceUsage(state: .opening)))
        case .usageStopping: return DeviceSurfaceInput(power: .notInUse(DeviceSurfaceUsage(state: .stopping)))
        case .usageReconnecting: return DeviceSurfaceInput(power: .notInUse(DeviceSurfaceUsage(state: .reconnecting)))
        case let .usageFailed(code, reason):
            return DeviceSurfaceInput(power: .notInUse(DeviceSurfaceUsage(
                state: .failed,
                failureCode: code,
                failureReason: reason
            )))
        case .connecting: return DeviceSurfaceInput(power: .ready, mirror: .connecting)
        case let .reconnecting(attempt): return DeviceSurfaceInput(power: .ready, mirror: .reconnecting(attempt: attempt))
        case let .mirrorLost(failure): return DeviceSurfaceInput(power: .ready, mirror: failure.map { .failed($0) } ?? .closed)
        case .mirrorTaken:
            return DeviceSurfaceInput(
                power: .ready,
                mirror: .failed(DeviceSurfaceFailure(token: "sample", mediaSessionTaken: true))
            )
        case let .cameraPermissionRequired(denied):
            return DeviceSurfaceInput(
                power: .ready,
                mirror: .failed(DeviceSurfaceFailure(
                    token: "sample",
                    retryable: false,
                    cameraPermissionRequired: !denied,
                    cameraPermissionDenied: denied
                ))
            )
        case .preparingInput: return DeviceSurfaceInput(power: .probing)
        case let .inputUnavailable(failure): return DeviceSurfaceInput(power: .inputUnavailable(failure))
        }
    }
}
