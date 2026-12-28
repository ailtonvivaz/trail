import Foundation
import Observation
import TrailClient
import TrailMedia
import TrailMirror

/// The device a canvas draws, as the canvas needs to know it.
public struct CanvasDevice: Sendable, Hashable {
    public let id: String
    public let name: String
    public let platform: DevicePlatform
    public let isPhysical: Bool

    public let runtimeVersion: String?

    public init(id: String, name: String, platform: DevicePlatform, isPhysical: Bool, runtimeVersion: String? = nil) {
        self.runtimeVersion = runtimeVersion
        self.id = id
        self.name = name
        self.platform = platform
        self.isPhysical = isPhysical
    }
}

/// The system's own buttons under the screen.
public enum DeviceSystemButton: Sendable, Hashable, CaseIterable {
    case home, back, appSwitcher

    /// What a whole device of this platform has.
    public static func all(isAndroid: Bool) -> Set<DeviceSystemButton> {
        isAndroid ? [.home, .back, .appSwitcher] : [.home, .appSwitcher]
    }
}

/// What the canvas controls read of the device, as one value so the model answers it from whatever
/// it already observes. Reading it inside a view body tracks every property the model reads to
/// build it.
public struct DeviceControlsState: Sendable, Equatable {
    /// Whether the session takes input now; every pill but the Desktop's gallery waits for it.
    public var acceptsInput: Bool
    /// The system's buttons this device answers to.
    public var systemButtons: Set<DeviceSystemButton>
    /// Whether the device turns through Trail's rotate control.
    public var canRotate: Bool
    /// Whether the device folds; nil until anything tells (the live geometry or a cached shell).
    public var foldability: Bool?
    /// The poses the daemon said the device can hold.
    public var supportedPoses: [FoldPoseName]
    /// The daemon's name for how the device is held (`DevicePhysicalOrientation` raw value).
    public var physicalOrientation: String?
    /// Whether the lit screen is in a landscape shape.
    public var screenShowsWide: Bool
    /// Degrees of the hinge now (while the slider drags, the angle being driven).
    public var hingeAngle: Double
    /// What keeps `acceptsInput` off, for the log.
    public var inputBlockers: [String]

    public init(
        acceptsInput: Bool,
        systemButtons: Set<DeviceSystemButton>,
        canRotate: Bool,
        foldability: Bool?,
        supportedPoses: [FoldPoseName],
        physicalOrientation: String?,
        screenShowsWide: Bool,
        hingeAngle: Double,
        inputBlockers: [String] = []
    ) {
        self.acceptsInput = acceptsInput
        self.systemButtons = systemButtons
        self.canRotate = canRotate
        self.foldability = foldability
        self.supportedPoses = supportedPoses
        self.physicalOrientation = physicalOrientation
        self.screenShowsWide = screenShowsWide
        self.hingeAngle = hingeAngle
        self.inputBlockers = inputBlockers
    }
}

/// What a canvas control or notice asks of the device.
public enum DeviceCanvasAction: Sendable, Equatable {
    case home
    case back
    case appSwitcher
    case rotate(clockwise: Bool)
    case setRotationAutomatic(Bool)
    case setPose(FoldPoseName)
    /// Moves the real hinge live while the slider drags.
    case driveHinge(to: Double)
    case endHingeDrive
    /// An action of a notice of the ladder (`DeviceSurfaceOverlay`).
    case surface(DeviceSurfaceAction)
}

/// The seam between the shared device canvas and each app's own workspace: reference-typed and
/// observable, so the canvas reads it where it draws and tracks only what it reads.
@MainActor
public protocol DeviceCanvasModel: AnyObject, Observable {
    var canvasDevice: CanvasDevice { get }
    var rotationLock: RotationLockController { get }
    var controls: DeviceControlsState { get }
    /// The device's sound on the Mac; nil where the app has none to change (a phone is not at the Mac).
    var soundOutput: SoundOutputController? { get }
    /// The cable of a physical device connecting or disconnecting, and a refused turn (a toast).
    var cableNotices: DeviceCableNoticeController { get }
    /// The toast the canvas shows now (`CanvasToast`), in its one place above the device controls. The default is the
    /// Scenario that just ended, then the cable notice; an app with toasts of its own (the Desktop's saved capture)
    /// answers with the newest.
    var canvasToast: CanvasToast? { get }
    /// Shows a Scenario's Run where the app has a window for it; nil where it has none.
    var openScenario: (@MainActor (TrailScenarioRun) -> Void)? { get }
    /// Whether the screen shows live; the status pill shows only over it.
    var showsLiveScreen: Bool { get }
    /// What the client knows of the device, as the ladder reads it. The canvas fills
    /// `mirrorPaused` itself, since it owns how long a drop must last to show.
    var surfaceInput: DeviceSurfaceInput { get }
    /// What the notices' words need beyond the ladder.
    var surfaceContext: DeviceSurfaceContext { get }
    /// Whether the device rests in the shape of `pose` now (the pill lights it).
    func restsInShape(of pose: FoldPoseName) -> Bool
    func perform(_ action: DeviceCanvasAction)

    // MARK: Mirror

    /// The device's live screen; nil where there is none to show (a scenario without a Mac).
    var canvasStream: MirrorStreamSession? { get }
    /// The fold driver with its 3D mirror; nil where the app runs none for this device. A driver
    /// of a device that does not fold keeps its mirror idle, and the canvas stays in 2D.
    var canvasFoldDriver: FoldDeviceDriver? { get }
    /// The device's shell artwork, resolved for its turn and pose.
    var deviceFrame: DeviceFrameController { get }
    /// Who else uses the device: the ring around it and the presence pill.
    var presence: DevicePresenceController { get }
    /// True when the model tells `presence` when to follow (`setFollowing`), from what its app
    /// knows of the mirror on screen. Otherwise the canvas follows for as long as SwiftUI shows it.
    var followsPresenceItself: Bool { get }
    /// The other Trail on this Mac whose screen of this device shows, watch-only, as the person
    /// tells it apart; nil when not watching. The bottom pill names it and offers Take Over
    /// (`DeviceCanvasAction.surface(.takeOver)`).
    var watchedTrailName: String? { get }
    /// The device's screen as the daemon last reported it.
    var screenGeometry: MirrorScreenGeometry? { get }
    /// Whether the device folds; nil until anything tells (the live geometry or a cached shell).
    var foldability: Bool? { get }
    /// Clockwise quarter turns the device is held at on screen; nil while unknown and on a
    /// foldable, which the 3D mirror turns.
    var heldQuarterTurns: Int? { get }
    /// Physical Android: the turns the shell-less mirror is shown at (`PhysicalAndroidHold`);
    /// nil on any other device.
    var physicalAndroidHeldTurns: Int? { get }
    /// A device drawn without a shell that only stands upright (0) or on its side (1), and whose
    /// stream always sends the picture upright: how it is held. nil on any other device.
    var bareScreenTurns: Int? { get }
    /// The device's session is ready: its hardware buttons and the hinge grip take input.
    var isReady: Bool { get }
    /// Bumps on every shake, so the device wobbles on screen.
    var shakeCount: Int { get }
    /// The vision simulation the screen is drawn through (`.none` without one).
    var screenEffect: VisualAccessibilityEffect { get }
    /// The live picture is gone, so the canvas pauses the mirror once it lasts. By default read
    /// from `canvasStream`; a model without a stream (sample data) can say it from what stands in.
    var canvasMirrorIsDown: Bool { get }
    func hardwareButton(_ button: MirrorHardwareButton, phase: HardwareButtonPhase)
}

extension DeviceCanvasModel {
    public var shakeCount: Int { 0 }
    public var soundOutput: SoundOutputController? { nil }
    public var watchedTrailName: String? { nil }
    public var refusesInput: Bool { watchedTrailName != nil || presence.isLocked }

    public func notifyBlockedInput() {
        presence.notifyBlockedInput(watchingOtherTrail: watchedTrailName != nil)
    }

    public var touchBlock: MirrorTouchBlock? {
        presence.touchBlock(
            watchingOtherTrail: watchedTrailName != nil,
            voiceOverBlocksTouch: canvasStream?.remoteTouches.isSuppressed == true
        )
    }

    public var canvasToast: CanvasToast? { presence.touchToast ?? scenarioToast ?? cableNotices.toast }
    public var openScenario: (@MainActor (TrailScenarioRun) -> Void)? { nil }

    /// How the Scenario that ran on this device ended, whoever started it.
    public var scenarioToast: CanvasToast? {
        guard let run = presence.finishedScenario else { return nil }
        let presence = presence
        let open = openScenario
        let title: LocalizedStringResource = switch run.verdict {
        case "passed": "scenario.toast.passed"
        case "cancelled": "scenario.toast.stopped"
        default: Self.failureTitle(run, canOpen: open != nil)
        }
        return CanvasToast(
            id: "scenario-\(run.id)",
            leading: .symbol(run.systemImage),
            title: title,
            // A failure waits to be read.
            lifetime: run.verdict == "failed" ? nil : .seconds(6),
            button: open.map { open in
                (title: "scenario.toast.view", perform: { @MainActor in
                    presence.dismissFinishedScenario()
                    open(run)
                })
            },
            dismiss: { presence.dismissFinishedScenario() }
        )
    }

    /// With no window to look at, the notice itself says where it failed.
    private static func failureTitle(_ run: TrailScenarioRun, canOpen: Bool) -> LocalizedStringResource {
        guard !canOpen, let step = run.steps.first(where: { $0.verdict == "failed" }) else { return "scenario.toast.failed" }
        return "scenario.toast.failed_at \(step.index + 1) \(run.steps.count)"
    }
    public var screenEffect: VisualAccessibilityEffect { .none }

    /// The live picture is gone: connecting, reconnecting, failed or closed. A new display target
    /// (a turn, a fold) keeps its picture while the keyframe comes, so it never counts. A live
    /// screen without a stream has no picture to lose.
    public var canvasMirrorIsDown: Bool {
        guard showsLiveScreen, let stream = canvasStream else { return false }
        return Self.streamIsDown(stream)
    }

    /// Whether `stream` has lost its live picture, as `canvasMirrorIsDown` reads it.
    public static func streamIsDown(_ stream: MirrorStreamSession) -> Bool {
        switch stream.state {
        case .ready: return false
        case .waitingForKeyframe, .suspended: return !stream.hasPresentedFrame
        // Attempt 0 is the reopen after a visibility pause, keeping its last frame; a later
        // attempt is a real connection loss, whose stale frame must not pass as live.
        case let .reconnecting(attempt): return !stream.hasPresentedFrame || attempt >= 1
        case .idle, .connecting, .closed, .failed: return true
        }
    }
}

extension TrailScenarioRun {
    /// How the Run ended, as a symbol.
    var systemImage: String { verdict == "passed" ? "trail.success" : verdict == "cancelled" ? "trail.stop" : "trail.error" }
}

extension DeviceCanvasModel {
    public var followsPresenceItself: Bool { false }
    public var bareScreenTurns: Int? { nil }

    /// The touches a screen reader restriction mutes: those of a live iOS simulator's screen.
    public var readerRestrictedTouches: MirrorRemoteTouches? {
        guard canvasDevice.platform == .ios, !canvasDevice.isPhysical,
              let stream = canvasStream, stream.state.acceptsInput else { return nil }
        return stream.remoteTouches
    }
}
