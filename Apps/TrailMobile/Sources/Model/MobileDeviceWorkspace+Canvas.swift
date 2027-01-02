import Foundation
import TrailAppUI
import TrailClient
import TrailLogging
import TrailMedia
import TrailMirror

/// The shared device canvas (`DeviceCanvas`) draws and drives this client's workspace through this
/// seam, as it does Trail Desktop's: the same shell, mirror, notices, pills and words on both.
/// Without a stream the link says where the mirror stands (DEBUG sample data adds the scenario's
/// surface).
extension MobileDeviceWorkspace: DeviceCanvasModel {
    /// Presence follows the visible mirrors (`trackPresence`), not the canvas' own lifetime.
    var followsPresenceItself: Bool { true }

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
        #if DEBUG
        if sample?.surface != nil { return false }
        #endif
        return device.isHostUp && device.isActive && device.heldByOtherTrail == nil && device.guidance == nil
    }

    /// Reads the observable members it builds from, so a view that reads it follows each of them.
    var controls: DeviceControlsState {
        let fold = foldDriver?.fold
        var blockers: [String] = []
        if !isReady { blockers.append("notReady") }
        if link != .live { blockers.append("link") }
        return DeviceControlsState(
            acceptsInput: blockers.isEmpty,
            systemButtons: DeviceSystemButton.all(isAndroid: device.platform == .android),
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

    /// Whether the device folds, as its Mac reports its screen or shell. Nil until the Mac said.
    var foldability: Bool? {
        #if DEBUG
        if sample != nil { return device.family == .foldable }
        #endif
        return screenGeometry?.isFoldable ?? deviceFrame.frame?.screenGeometry.isFoldable
    }

    /// The device as the screen shows it live: a virtual device that runs, a physical one in use,
    /// or while watching another Trail's Session so the first frame can land.
    var showsLiveScreen: Bool {
        if watchStream != nil { return true }
        #if DEBUG
        if sample != nil, device.heldByOtherTrail != nil, pendingAction != .takeOver { return true }
        #endif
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

    /// A foldable's turn is its 3D mirror's; any other device's is this client's Rotate.
    var heldQuarterTurns: Int? {
        if foldDriver != nil, folds { return nil }
        return heldTurns
    }

    /// A physical Android device shows its screen alone, turned as this client holds it.
    var physicalAndroidHeldTurns: Int? {
        guard device.platform == .android, device.isPhysical else { return nil }
        return heldTurns
    }

    /// Without a stream, `mirrorWithoutStream` says whether it is down.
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
        #if DEBUG
        if let surface = sample?.surface { return Self.sampleInput(for: surface) }
        #endif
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
        #if DEBUG
        if let surface = sample?.surface { return Self.sampleInput(for: surface).power }
        #endif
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

    /// Where the mirror stands without a stream: the link; nil while it shows.
    private var mirrorWithoutStream: DeviceSurfaceInput.Mirror? {
        #if DEBUG
        if let surface = sample?.surface {
            return Self.isMirrorRung(surface) ? Self.sampleInput(for: surface).mirror : nil
        }
        #endif
        return mirrorTrouble
    }
}
