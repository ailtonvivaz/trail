import TrailLogging
import CoreGraphics
import CoreVideo
import Darwin
import Foundation
import Observation
import QuartzCore
import RealityKit
import TrailMedia
import simd
import TrailClient

/// Loads the 3D model a device is drawn on, in the finish asked for; nil when there is none here
/// (the mirror stays 2D). Trail Desktop and Trail Mobile each pass their own: the daemon serves the
/// iPhone Duo's (`DeviceModelLibrary`); the Pixel Fold's is built from the AVD skin on the Mac.
public typealias FoldModelSource = @MainActor (
    _ model: FoldDeviceModel,
    _ deviceID: String,
    _ shell: FoldShellColor
) async throws -> (any FoldModel)?


/// Drives the 3D mirror of a foldable device. Once the model loads the device is always drawn
/// in 3D: the daemon's hinge angle picks the fold clip's frame, the pose places the whole device
/// (`FoldSceneTuning`), the lit panel's live frames are mapped onto its screen, and every change
/// sweeps (hinge, orientation and placement together). The 2D mirror shows only until the model
/// is ready and then crossfades away once.
///
/// Platform-neutral: the Mac and iPhone/iPad hosts (`FoldMetalHostView`) tick `drawFrame`, tell
/// it the appearance (`shellChanged`) and the layout; the model comes from `FoldModelSource`.
@MainActor
@Observable
public final class FoldMirrorController {
    /// Idle scenes of the devices left last, one per device, handed back to the next workspace of
    /// the same device; a live renderer is never shared.
    private static var idleScenes = FoldIdleSceneCache()
    @ObservationIgnored private var deviceID: String?
    /// The screen shows the picture kept from the last visit (`FoldIdleScene`), not a live frame.
    /// Optimistic: it shows sharp, as a return usually gets its live video in
    /// under a second; past `cachedFrameOverdue` it goes out of focus as a paused mirror does.
    public private(set) var showsCachedFrame = false
    /// The kept picture waited too long for the live video: it shows out of focus
    /// (`VisualAccessibilityEffect.pausedMirror`) and the canvas says it prepares.
    public private(set) var cachedFrameIsOverdue = false
    /// A model is wanted for the device (`activate` until `deactivate`).
    public var isActive: Bool { active }
    /// The device is not live (stopped, booting): the model rests dark in the posture it boots
    /// in, so a device with a 3D model never shows its 2D shell (owner: nothing rather than 2D).
    public private(set) var restsOffline = false
    @ObservationIgnored private var restingFold: MirrorDeviceFold?
    /// Whether the 3D view exists in the hierarchy.
    public private(set) var isThreeDMounted = false
    /// Keep the 2D fallback hidden while a supported 3D model prepares its first live frame.
    public private(set) var waitingForThreeD = false
    /// The 3D view's share of the crossfade; the 2D mirror takes the rest.
    public private(set) var threeDOpacity: Double = 0
    /// The pose whose placement the 3D view shows (for the tuning inspector).
    public private(set) var placementPose: FoldPoseName?
    /// The half the person chose to hold still; `nil` lets the pose decide.
    public var fixedHalf: FoldReferenceHalf? {
        didSet {
            guard fixedHalf != oldValue else { return }
            reconcile()
            bump()
        }
    }
    /// The half held still right now: the chosen one, else the one the hinge angle calls for.
    public private(set) var effectiveFixedHalf: FoldReferenceHalf = .middle
    /// Where the hinge grip sits, beside the turning half's free edge as drawn; nil until the
    /// model shows.
    public private(set) var edgeGrip: FoldEdgeGrip?
    public private(set) var buttonAnchors: [FoldButtonAnchor] = []
    public private(set) var buttonDeviceOutline: [CGPoint] = []
    /// The device's outline as drawn, in every pose and through animations (`buttonDeviceOutline`
    /// empties while the buttons are off): a device's own window hangs its resize corners on it.
    public private(set) var drawnDeviceOutline: [CGPoint] = []
    @ObservationIgnored private var buttonStates: [FoldButton: HardwareButtonControlState] = [:]
    @ObservationIgnored private var buttonPushes: [FoldButton: Float] = [:]
    @ObservationIgnored private var buttonTargets: [FoldButton: Float] = [:]
    @ObservationIgnored private var lastButtonTick: CFTimeInterval?
    @ObservationIgnored private var buttonVisibilityPose: FoldPose?
    @ObservationIgnored private var buttonVisibilityCamera: FoldCamera?
    @ObservationIgnored private var visibleButtons: Set<FoldButton> = []
    /// The placement a turn by hand let go to; it holds over the pose the daemon names (the
    /// hinge alone does not tell the tent from the others) until a pose is chosen.
    public var heldPlacement: FoldPoseName? {
        didSet {
            guard heldPlacement != oldValue else { return }
            reconcile()
            bump()
        }
    }
    /// The model is being turned by hand.
    public private(set) var isTurning = false

    @ObservationIgnored public let tuning: FoldSceneTuning
    @ObservationIgnored private let stream: MirrorStreamSession
    @ObservationIgnored private let modelSource: FoldModelSource
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var renderer: FoldSceneRenderer?
    @ObservationIgnored private var unavailable = false
    /// The model could not be fetched or loaded (a dropped link, a Mac busy restarting): unlike
    /// a model that does not exist, it is tried again (`retryModel`).
    @ObservationIgnored private var loadFailed = false
    private var active = false

    // Model
    /// The device whose model the mirror shows (`activate(model:)`): the client picks it by the
    /// device's hardware model; nil until told.
    @ObservationIgnored public private(set) var deviceModel: FoldDeviceModel?
    /// The device's finish follows the appearance of the screen it is shown on, as Device Hub
    /// follows the Mac's (`shellChanged`).
    @ObservationIgnored private var shell: FoldShellColor
    /// Applies finish changes in order (`FoldFinishPump`).
    @ObservationIgnored private let finishPump = FoldFinishPump()

    // Device state
    @ObservationIgnored private var fold: MirrorDeviceFold?
    @ObservationIgnored private var geometry: MirrorScreenGeometry?
    @ObservationIgnored private var latestFrame: CVPixelBuffer?
    /// The interface's turn `latestFrame` was drawn at, as its stream epoch declares it (protocol
    /// 1.82); nil when the daemon declares none. The screen geometry is read apart from the
    /// frames and lands before or after a turn's first one.
    @ObservationIgnored private var latestFrameRotation: ScreenContentRotation?
    /// `latestFrame` is the picture kept from the last visit, not one this stream decoded.
    @ObservationIgnored private var latestFrameIsKept = false
    /// The interface turn of the frame on the lit screen now: input and remote touches map
    /// through the same turn the picture was drawn at.
    @ObservationIgnored private var shownFrameRotation: ScreenContentRotation?
    /// The picture on the lit panel now and the turn it was drawn at: what a scene keeps when it
    /// goes idle or its stream starts over. `latestFrame` can be a newer frame not shown yet (its
    /// geometry not in), so it is never the one kept.
    @ObservationIgnored private var shownPicture: CVPixelBuffer?
    @ObservationIgnored private var shownPictureRotation: ScreenContentRotation?
    @ObservationIgnored private var frameDirty = false
    @ObservationIgnored private var highlights: [FoldScreenHighlight] = []
    /// The touch under the pointer on the lit screen (`TouchTrail`): while it shows, the frame
    /// is rewritten with it every display tick.
    @ObservationIgnored private var touch = TouchTrail()
    /// Whether the last frame written had remote touches on it: their fading needs one rewrite
    /// without them.
    @ObservationIgnored private var drewRemoteTouches = false
    /// Every pose drawn, as drawn (a recording Clip keeps them: `ClipLibrary.recordView`).
    @ObservationIgnored public var onDrawn: ((FoldPose) -> Void)?
    /// The pose last drawn.
    @ObservationIgnored public private(set) var drawnPose: FoldPose?
    @ObservationIgnored private var visualEffect: VisualAccessibilityEffect = .none
    @ObservationIgnored private var shownPanel: FoldPanel?
    /// The other panel while it still draws during a fold (Device Hub shows both): the
    /// companion stream's frames, or the panel the lit one just replaced. It goes dark once it
    /// stops drawing.
    @ObservationIgnored private var companionPanel: FoldPanel?
    @ObservationIgnored private var companionFrame: CVPixelBuffer?
    @ObservationIgnored private var companionDirty = false
    @ObservationIgnored private var companionDrewAt: CFTimeInterval = 0
    @ObservationIgnored private var heldSince: CFTimeInterval?
    /// Asks the workspace to re-read the screen geometry: a frame that never matches it means
    /// the geometry is stale (seen at startup), and the frame cannot be placed without it.
    @ObservationIgnored public var onStaleGeometry: (() -> Void)?
    /// Set while the workspace re-reads the geometry of a new stream epoch: a turn can keep
    /// the frame size, so its frames wait for the new rotation instead of showing upside down.
    @ObservationIgnored public var awaitsGeometry = false

    // Presentation state
    @ObservationIgnored private var displayed: FoldPose?
    @ObservationIgnored private var animation: Animation?
    /// While the device's own window turns with it, the camera frames the device where the
    /// animation ends: the device keeps one size as it turns instead of the camera refitting each
    /// frame's outline.
    @ObservationIgnored public var framesAnimationEnd = false
    /// The room a see-through window keeps for the device open, as laid out now; nil elsewhere.
    @ObservationIgnored public var reservedBox: CGRect?
    @ObservationIgnored private var shareAnimation: ShareAnimation?
    @ObservationIgnored private var renderedCamera: FoldCamera?
    /// Set when this tick placed a new video frame on the lit panel, or a companion frame on the
    /// other one (render timing log).
    @ObservationIgnored private var placedVideoFrame = false
    @ObservationIgnored private var placedCompanionFrame: FoldPanel?
    /// Bumped on every input that can change the picture (decoded frame, fold reading, drive,
    /// tuning edit, orientation, resize, animation step); a vsync renders iff it moved.
    @ObservationIgnored private var revision: UInt64 = 1
    @ObservationIgnored private var renderedRevision: UInt64 = 0
    @ObservationIgnored private var viewSize: CGSize = .zero
    @ObservationIgnored private var contentRect: CGRect?
    @ObservationIgnored private var phase: Phase = .loading
    @ObservationIgnored private var frameCost = FoldFrameCost()
    /// The inner screen's free edge on the half the clip turns, in texture points (top-left
    /// origin): its middle and two points down it. Found once the model loads.
    @ObservationIgnored private var freeEdge: FoldFreeEdge?
    /// The free edge's view point at every whole hinge degree, taken when the grip is grabbed.
    @ObservationIgnored private var edgeDrag: FoldEdgeDrag?
    @ObservationIgnored private var turn: FoldTurn?
    /// The orientation the shown placement holds the device in (the last target's).
    @ObservationIgnored private var placementHolding: String?

    private enum Phase: Equatable {
        /// Nothing shows while the model loads (the loading indicator, never the 2D shell).
        case loading
        /// 3D is mounted and waits for its first drawn frame before fading in.
        case preparing
        case fadingIn(until: CFTimeInterval)
        case threeD
    }

    private struct Animation {
        let from: FoldPose
        let to: FoldPose
        let start: CFTimeInterval
        let duration: CFTimeInterval
        /// A hinge sweep plays the daemon's own curve, so the model and the real hinge move
        /// together; a turn alone eases in and out.
        let followsHinge: Bool
    }

    /// The real hinge's sweep for a pose (sent with the change) and the model's: one clock.
    public static let poseSweepMilliseconds = 1_500

    /// The fixed half changing under a live drive: the hinge follows the hand at once, the
    /// share of the fold that turns the whole model eases to the new half.
    private struct ShareAnimation {
        let from: Double
        let to: Double
        let start: CFTimeInterval

        static let duration: CFTimeInterval = 0.45

        func value(at now: CFTimeInterval) -> Double {
            let fraction = min(max((now - start) / Self.duration, 0), 1)
            return from + (to - from) * FoldMirrorController.ease(fraction)
        }

        func isFinished(at now: CFTimeInterval) -> Bool { now - start >= Self.duration }
    }

    public static let fadeDuration: CFTimeInterval = 0.18

    /// `shell` is the finish to start with (the host's appearance as far as it is known); the
    /// host view keeps it current through `shellChanged`.
    public init(
        stream: MirrorStreamSession,
        modelSource: @escaping FoldModelSource,
        shell: FoldShellColor = .light,
        tuning: FoldSceneTuning = .shared
    ) {
        self.stream = stream
        self.modelSource = modelSource
        self.shell = shell
        self.tuning = tuning
    }

    // MARK: Lifecycle

    /// Starts loading `model` for a foldable device. Without the model here (no Xcode 27 for the
    /// Duo, no art yet for an Android fold, a Mac that cannot serve it) the mirror stays 2D; an
    /// Android fold retries once the daemon has its art (`retryUnavailableModel`).
    /// `showsCachedPose`: a reused scene shows at once in the pose it kept (a live device coming
    /// back); a stopped one waits for its resting posture instead (`restOffline`).
    public func activate(model: FoldDeviceModel, deviceID: String, showsCachedPose: Bool = true) {
        self.deviceID = deviceID
        if model != deviceModel {
            // Another device's model: drop this one's and load that one, available or not.
            deactivate()
            renderer = nil
            deviceModel = model
            unavailable = false
            loadFailed = false
        }
        guard !active, !unavailable else { return }
        active = true
        waitingForThreeD = true
        // Frames are decoded from the start: switching decoding on later resets the decoder
        // mid-stream, and a static screen may never send the IDR it then needs.
        stream.onPresentedFrame { [weak self] frame in
            self?.frameArrived(frame)
        }
        stream.onCompanionFrame { [weak self] frame in
            self?.companionArrived(frame)
        }
        if renderer == nil, let cached = Self.idleScenes.take(deviceID: deviceID, model: model) {
            renderer = cached.renderer
            if showsCachedPose, let pose = cached.pose, let panel = cached.panel {
                displayed = pose
                shownPanel = panel
                // Only a kept picture reads as one; a scene without one waits for the live video.
                showsCachedFrame = cached.frame != nil
                cachedFrameIsOverdue = false
                // Already on the screen's texture: it is uploaded again only to go out of focus.
                latestFrame = cached.frame
                latestFrameRotation = cached.frameRotation
                latestFrameIsKept = cached.frame != nil
                shownPicture = cached.frame
                shownPictureRotation = cached.frameRotation
                // The cached picture is not a live frame: input maps by the geometry's turn.
                shownFrameRotation = nil
                phase = .threeD
                isThreeDMounted = true
                threeDOpacity = 1
                waitingForThreeD = false
                bump()
            }
            if cached.renderer.model.shell != shell { applyShell(shell) }
        }
        if let renderer {
            placeButtons(renderer)
            freeEdge = Self.freeEdge(renderer)
            reconcile()
        } else {
            loadTask = Task { [weak self] in
                await self?.load()
            }
        }
    }

    /// Shows the model at rest with its panels dark, in the posture the device boots in (an
    /// Android fold: its AVD's hinge default; read from the shell resolved while not live).
    public func restOffline(panel: FoldPanel) {
        let resting = MirrorDeviceFold(
            pose: panel == .inner ? .open : .closed,
            panel: panel,
            hingeAngleDegrees: panel == .inner ? 180 : 0,
            physicalOrientation: nil
        )
        guard !restsOffline || restingFold != resting else { return }
        MirrorLog.fold.debug("Fold mirror rests offline panel=\(String(describing: panel), privacy: .private)")
        restsOffline = true
        restingFold = resting
        // What the device showed live is gone: its panels go dark.
        latestFrame = nil
        latestFrameRotation = nil
        latestFrameIsKept = false
        shownFrameRotation = nil
        shownPicture = nil
        shownPictureRotation = nil
        frameDirty = false
        companionFrame = nil
        companionDirty = false
        companionPanel = nil
        shownPanel = nil
        showsCachedFrame = false
        cachedFrameIsOverdue = false
        // A stopped device does not move: the model is placed in the resting posture at once, never
        // swept there from the pose a reused scene kept (closed, then opening, then resized).
        displayed = nil
        animation = nil
        shareAnimation = nil
        if let renderer {
            renderer.blank(.cover)
            renderer.blank(.inner)
        }
        bump()
        reconcile()
    }

    /// The device is live again: its own fold reading and pictures take over.
    public func endOfflineRest() {
        guard restsOffline else { return }
        MirrorLog.fold.debug("Fold mirror leaves the offline rest")
        restsOffline = false
        restingFold = nil
        bump()
        reconcile()
        // A model that failed while the device was stopped (`device_not_ready`) loads now.
        retryModel()
    }

    /// The workspace starts its stream over (a retry after it failed) and keeps the scene on screen:
    /// the picture on the lit panel becomes the kept one, sharp and then out of focus when the new
    /// stream is overdue, as on a return. What belonged to the old stream goes: a decoded frame not
    /// shown yet, the companion panel's picture, a frame held for its geometry.
    public func streamRestarts() {
        guard active else { return }
        if let companionPanel, companionPanel != shownPanel, let renderer {
            renderer.blank(companionPanel)
        }
        companionPanel = nil
        companionFrame = nil
        companionDirty = false
        heldSince = nil
        defer { bump() }
        // Already the kept picture (a return that reused its scene): its wait goes on as it was.
        if latestFrameIsKept, showsCachedFrame { return }
        guard let shownPicture, shownPanel != nil, !restsOffline else {
            latestFrame = nil
            latestFrameRotation = nil
            latestFrameIsKept = false
            frameDirty = false
            return
        }
        MirrorLog.fold.debug("Fold mirror stream restarts; the shown picture is kept")
        latestFrame = shownPicture
        latestFrameRotation = shownPictureRotation
        latestFrameIsKept = true
        // Already on the screen's texture: it is uploaded again only to go out of focus.
        frameDirty = false
        // Not a live frame any more: input maps by the geometry's turn.
        shownFrameRotation = nil
        showsCachedFrame = true
        cachedFrameIsOverdue = false
    }

    /// Loads the model again when it was unavailable and its source can appear while the app
    /// runs: an Android fold's art, which the daemon downloads when it resolves the device frame and
    /// announces on `deviceArt` (`DeviceFrameController.onResolved`). The Duo's model comes with
    /// Xcode and is not retried.
    public func retryUnavailableModel() {
        guard active, unavailable, renderer == nil, let deviceModel, deviceModel.androidSpec != nil else { return }
        MirrorLog.fold.debug("Fold mirror retries its model device=\(deviceModel, privacy: .public)")
        unavailable = false
        waitingForThreeD = true
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.load()
        }
    }

    public func deactivate() {
        guard active else { return }
        active = false
        loadTask?.cancel()
        loadTask = nil
        stream.onPresentedFrame(nil)
        stream.onCompanionFrame(nil)
        // Release this scene to a bounded idle cache. Another live workspace cannot take it.
        if let renderer, let deviceModel, let deviceID {
            Self.idleScenes.store(FoldIdleScene(
                deviceID: deviceID,
                device: deviceModel,
                renderer: renderer,
                pose: displayed,
                panel: shownPanel,
                frame: shownPicture,
                frameRotation: shownPictureRotation
            ))
            self.renderer = nil
        }
        latestFrame = nil
        latestFrameRotation = nil
        latestFrameIsKept = false
        shownFrameRotation = nil
        shownPicture = nil
        shownPictureRotation = nil
        shownPanel = nil
        companionPanel = nil
        companionFrame = nil
        companionDirty = false
        displayed = nil
        animation = nil
        renderedCamera = nil
        edgeGrip = nil
        buttonAnchors = []
        buttonDeviceOutline = []
        buttonStates = [:]
        buttonVisibilityPose = nil
        buttonVisibilityCamera = nil
        visibleButtons = []
        buttonPushes = [:]
        buttonTargets = [:]
        lastButtonTick = nil
        edgeDrag = nil
        freeEdge = nil
        turn = nil
        isTurning = false
        placementPose = nil
        phase = .loading
        isThreeDMounted = false
        waitingForThreeD = false
        showsCachedFrame = false
        cachedFrameIsOverdue = false
        restsOffline = false
        restingFold = nil
        threeDOpacity = 0
    }

    private func load() async {
        let started = ContinuousClock.now
        guard let deviceModel else { return }
        do {
            // The finish the host reports now (`shellChanged`); a change during the load updates
            // `self.shell` and is applied below.
            let shell = self.shell
            guard let model = try await modelSource(deviceModel, deviceID ?? "", shell) else {
                unavailable = true
                waitingForThreeD = false
                MirrorLog.fold.debug(
                    "Fold mirror stays 2D: model unavailable device=\(deviceModel.rawValue, privacy: .private)"
                )
                return
            }
            try Task.checkCancellation()
            let renderer = try await FoldSceneRenderer(model: model)
            try Task.checkCancellation()
            guard active, self.deviceModel == deviceModel else { return }
            self.renderer = renderer
            placeButtons(renderer)
            freeEdge = Self.freeEdge(renderer)
            if self.shell != shell { applyShell(self.shell) }
            MirrorLog.fold.info(
                "Fold mirror ready device=\(deviceModel.rawValue, privacy: .private) elapsedMs=\(Int(started.duration(to: .now) / .milliseconds(1)), privacy: .public) footprintMB=\(FoldFrameCost.footprintMegabytes(), privacy: .public)"
            )
            reconcile()
        } catch is CancellationError {
            MirrorLog.fold.debug("Fold mirror load cancelled")
        } catch {
            loadFailed = true
            waitingForThreeD = false
            MirrorLog.fold.debug(
                "Fold mirror stays 2D until retried: model load failed error=\(error: error)"
            )
        }
    }

    /// Loads the model again after a failed load, when the mirror is shown again; a model that
    /// does not exist is not asked for again.
    public func retryModel() {
        guard active, loadFailed, renderer == nil else { return }
        loadFailed = false
        waitingForThreeD = true
        MirrorLog.fold.debug("Fold mirror retries its model")
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            await self?.load()
        }
    }

    // MARK: Appearance

    /// The host's appearance changed (the Mac's, the iPhone's trait collection): the device takes
    /// the matching finish.
    public func shellChanged(_ wanted: FoldShellColor) {
        guard wanted != shell else { return }
        shell = wanted
        applyShell(wanted)
    }

    private func applyShell(_ wanted: FoldShellColor) {
        guard let model = renderer?.model else { return }
        #if os(macOS)
        // One change at a time, always ending in the finish asked for last: a change that
        // finishes after a newer one never leaves the body in the older finish.
        finishPump.request(wanted) { [weak self] shell in
            do {
                try await model.applyFinish(shell)
            } catch {
                MirrorLog.fold.debug(
                    "Fold mirror keeps its finish: materials unavailable shell=\(shell.rawValue, privacy: .private) error=\(error: error)"
                )
            }
            self?.bump()
        }
        #else
        _ = model
        reloadModel(shell: wanted)
        #endif
    }

    #if !os(macOS)
    /// iOS loads the model again in the wanted finish and swaps the whole renderer: moving
    /// materials from a second copy of the model into the one being drawn crashes RealityKit's
    /// render thread there once that copy is released (seen on iPad).
    private func reloadModel(shell wanted: FoldShellColor) {
        guard let deviceModel, let deviceID else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                guard let model = try await modelSource(deviceModel, deviceID, wanted) else { return }
                let renderer = try await FoldSceneRenderer(model: model)
                guard self.shell == wanted, self.active, self.renderer != nil, self.deviceModel == deviceModel
                else { return }
                self.renderer = renderer
                placeButtons(renderer)
                self.freeEdge = Self.freeEdge(renderer)
                self.renderedCamera = nil
                self.displayed = nil
                // The new renderer has no picture yet: both panels are drawn again.
                if self.latestFrame != nil { self.frameDirty = true }
                if self.companionFrame != nil { self.companionDirty = true }
                self.bump()
                self.reconcile()
            } catch {
                MirrorLog.fold.debug(
                    "Fold mirror keeps its finish: model reload failed shell=\(wanted.rawValue, privacy: .private) error=\(String(describing: error), privacy: .private)"
                )
            }
        }
    }
    #endif

    // MARK: Inputs

    public func foldChanged(_ fold: MirrorDeviceFold?) {
        guard self.fold != fold else { return }
        self.fold = fold
        if let turn {
            MirrorLog.fold.info(
                "Fold mirror holds the hand's pose; the fold waits for the let-go panning=\(turn.panning, privacy: .public) rolling=\(turn.rolling, privacy: .public)"
            )
        }
        MirrorLog.fold.debug(
            "Fold mirror fold pose=\(fold?.pose?.rawValue ?? "none", privacy: .private) panel=\(fold?.panel.map { "\($0)" } ?? "none", privacy: .private) hinge=\(fold?.hingeAngleDegrees ?? -1, privacy: .public) orientation=\(fold?.physicalOrientation ?? "none", privacy: .private)"
        )
        bump()
        reconcile()
    }

    /// A live hinge drive (the slider): the model follows the commanded angle at once, before
    /// the daemon's next reading, and keeps the current placement.
    public func hingeDriven(_ degrees: Double) {
        guard let fold else { return }
        self.fold = MirrorDeviceFold(
            pose: nil,
            panel: fold.panel,
            hingeAngleDegrees: degrees,
            physicalOrientation: fold.physicalOrientation
        )
        bump()
        reconcile(live: true)
    }

    public func geometryChanged(_ geometry: MirrorScreenGeometry?) {
        guard self.geometry != geometry else { return }
        self.geometry = geometry
        MirrorLog.fold.debug(
            "Fold mirror geometry panel=\(geometry?.foldPanel.map { "\($0)" } ?? "none", privacy: .private) pixels=\(geometry?.pixelWidth ?? 0, privacy: .public)x\(geometry?.pixelHeight ?? 0, privacy: .public)"
        )
        if latestFrame != nil { frameDirty = true }
        bump()
        reconcile()
    }

    /// The 3D view covers the whole canvas; the model is framed inside `contentRect` (the
    /// screen area between the bars), and may pass behind them while it moves.
    public func layoutChanged(viewSize: CGSize, contentRect: CGRect?) {
        guard self.viewSize != viewSize || self.contentRect != contentRect else { return }
        self.viewSize = viewSize
        self.contentRect = contentRect
        bump()
    }

    public func drawableResized() {
        bump()
    }

    /// Elements markers on the lit screen; a still screen gets its last frame rewritten with them.
    public func highlightsChanged(_ highlights: [FoldScreenHighlight]) {
        guard highlights != self.highlights else { return }
        self.highlights = highlights
        guard latestFrame != nil else { return }
        frameDirty = true
        bump()
    }

    /// The touch under the pointer, drawn on the lit screen; a still screen gets its last frame
    /// rewritten with it.
    public func touchChanged(_ touch: TouchTrail) {
        guard touch != self.touch else { return }
        self.touch = touch
        guard latestFrame != nil else { return }
        frameDirty = true
        bump()
    }

    /// While a touch shows (the pointer's or a remote one), its frame is rewritten each tick so
    /// the trail ages; once all have faded, one last rewrite without them, then nothing.
    private func ageTouch() {
        let remote = !stream.remoteTouches.isEmpty
        guard !touch.isEmpty || remote || drewRemoteTouches, latestFrame != nil else { return }
        if !touch.isEmpty, !touch.isVisible(at: MirrorTouchClock.now) { touch.clear() }
        drewRemoteTouches = remote
        frameDirty = true
        bump()
    }

    /// The vision simulation the 2D mirror applies to its layer; both panels get it.
    public func visualEffectChanged(_ effect: VisualAccessibilityEffect) {
        guard effect != visualEffect else { return }
        visualEffect = effect
        if latestFrame != nil { frameDirty = true }
        if companionFrame != nil { companionDirty = true }
        bump()
    }

    /// The live video has not come within the optimistic wait (`FoldMirrorView`): the kept
    /// picture goes out of focus as a paused mirror's last frame, on the next display tick.
    public func cachedFrameOverdue() {
        guard showsCachedFrame, !cachedFrameIsOverdue else { return }
        MirrorLog.fold.debug("Fold mirror kept picture overdue; shown out of focus kept=\(self.latestFrameIsKept, privacy: .public)")
        cachedFrameIsOverdue = true
        if latestFrameIsKept { frameDirty = true }
        bump()
    }

    private func frameArrived(_ frame: CVPixelBuffer) {
        latestFrame = frame
        latestFrameIsKept = false
        latestFrameRotation = stream.decodedFrameGeometry?.contentRotation
        frameDirty = true
        bump()
    }

    private func companionArrived(_ frame: CVPixelBuffer) {
        companionFrame = frame
        companionDirty = true
        bump()
    }

    @ObservationIgnored private var shakeRequested = false
    @ObservationIgnored private var shaking: FoldShake?

    /// Sacudir: the model wobbles from the next frame on.
    public func shake() {
        shakeRequested = true
        bump()
    }

    private func bump() {
        revision &+= 1
    }

    /// The pose the device rests in now and how it is placed.
    private func target() -> (FoldPose, FoldPoseName)? {
        guard let fold = restsOffline ? restingFold : fold,
              let panel = fold.panel ?? geometry?.foldPanel
        else { return nil }
        // A named pose rests at its own angle: the guest's reading wanders a few degrees around
        // it, and following it would nudge the hinge once the daemon answers.
        let angle = fold.pose.flatMap { tuning.rotation(for: $0).hingeAngle }
            ?? FoldPresentation.snappedHingeAngle(fold.hingeAngleDegrees, panel: panel)
        // Between poses (no named pose) the placement stays; only the hinge follows. A fold
        // changed outside Trail (Device Hub) carries no pose name, so a hinge resting closed or
        // flat takes that pose's placement: keeping the tent's would show a closed device on edge.
        // A placement shows its own panel: one kept from before the lit panel changed (the
        // hinge opened a tent) goes to its counterpart for the panel lit now, never the dark side.
        let lit = { (pose: FoldPoseName?) in pose.map { FoldPresentation.placement($0, showing: panel) } }
        let poseKey = lit(heldPlacement)
            ?? fold.pose
            ?? FoldPresentation.restingPose(hingeAngle: angle, keeping: placementPose)
            ?? lit(placementPose)
            ?? (panel == .inner ? .open : .closed)
        // Held the way the device physically is, as Device Hub shows it: the daemon reads the
        // physical orientation from the guest, so an interface that does not turn (the cover's
        // home screen) reads sideways on a turned device. Without that reading, the way the lit
        // panel's interface is drawn.
        let holding = fold.physicalOrientation ?? geometry?.physicalOrientation
            ?? geometry.flatMap { geometry in
                guard geometry.foldPanel == panel, let deviceModel else { return nil }
                return FoldPresentation.interfaceOrientation(
                    panel: panel,
                    contentRotation: geometry.contentRotation,
                    device: deviceModel
                )
            }
        var rotation = tuning.placement(for: poseKey, holding: holding)
        rotation.reference = fixedHalf
            ?? FoldReferenceHalf.automatic(hingeAngle: angle, placement: poseKey, holding: holding)
        placementHolding = holding
        var pose = FoldPose(hingeAngle: angle, rotation: rotation, holding: holding)
        pose.scene = tuning.scene(for: poseKey, holding: holding)
        pose.foldTurnShare = Self.foldTurnShare(
            fixedHalf: fixedHalf,
            hingeAngle: angle,
            placement: poseKey,
            holding: holding
        )
        return (pose, poseKey)
    }

    /// The chosen half's share, else the automatic one for the placement and angle.
    private static func foldTurnShare(
        fixedHalf: FoldReferenceHalf?,
        hingeAngle: Double,
        placement: FoldPoseName?,
        holding: String?
    ) -> Double {
        fixedHalf?.foldTurnShare
            ?? FoldReferenceHalf.automaticShare(hingeAngle: hingeAngle, placement: placement, holding: holding)
    }

    private func reconcile(live: Bool = false) {
        // Under the hand the model goes where the hand puts it; the target takes over on letting go.
        guard turn == nil else { return }
        guard renderer != nil, let (target, poseKey) = target() else { return }
        // Runs every vsync: write observed state only when it changes.
        if placementPose != poseKey { placementPose = poseKey }
        let half = fixedHalf
            ?? FoldReferenceHalf.automatic(hingeAngle: target.hingeAngle, placement: poseKey, holding: placementHolding)
        if effectiveFixedHalf != half { effectiveFixedHalf = half }
        guard let current = displayed else {
            displayed = target
            phase = .preparing
            isThreeDMounted = true
            bump()
            return
        }
        if live {
            // The slider places the model where the hand is: easing between values that arrive
            // every frame would restart from rest each time and trail the hand in jerks.
            animation = nil
            let now = CACurrentMediaTime()
            // The automatic share moves with the angle and is placed as it comes; only a jump
            // (a half chosen mid-drag) eases.
            if abs(target.foldTurnShare - (shareAnimation?.to ?? current.foldTurnShare)) > Self.shareJump {
                shareAnimation = ShareAnimation(
                    from: current.foldTurnShare,
                    to: target.foldTurnShare,
                    start: now
                )
            }
            var placed = target
            if let shareAnimation { placed.foldTurnShare = shareAnimation.value(at: now) }
            guard current != placed else { return }
            displayed = placed
            bump()
            return
        }
        // Mid-ease, the share animation finishes the change on its own.
        if let shareAnimation, shareAnimation.to == target.foldTurnShare,
           var unshared = displayed
        {
            unshared.foldTurnShare = target.foldTurnShare
            if unshared == target { return }
        }
        if let animation {
            guard animation.to != target else { return }
        } else {
            guard current != target else { return }
        }
        // A new target mid-sweep continues from where the model is now.
        shareAnimation = nil
        let followsHinge = abs(target.hingeAngle - current.hingeAngle) > Self.hingeSweepThresholdDegrees
        animation = Animation(
            from: current,
            to: target,
            start: CACurrentMediaTime(),
            duration: followsHinge
                ? Double(Self.poseSweepMilliseconds) / 1_000
                : Self.sweepDuration(from: current, to: target),
            followsHinge: followsHinge
        )
        bump()
    }

    /// A change of share this large at once is a half chosen, not the automatic share moving.
    public static let shareJump = 0.2

    /// Smaller hinge changes (a reading settling near the pose) are not a sweep of their own.
    public static let hingeSweepThresholdDegrees = 1.0

    /// A turn without a hinge sweep takes as long as its angle needs.
    private static func sweepDuration(from: FoldPose, to: FoldPose) -> CFTimeInterval {
        let hinge = abs(to.hingeAngle - from.hingeAngle) / 180
        let turnDegrees = Double(acos(min(abs(simd_dot(from.scene.vector, to.scene.vector)), 1)) * 2) * 180 / .pi
        let turn = turnDegrees / 180
        return 0.3 + 0.6 * min(max(hinge, turn, abs(to.foldTurnShare - from.foldTurnShare)), 1)
    }

    public func buttonStateChanged(_ button: FoldButton, state: HardwareButtonControlState) {
        guard buttonStates[button] != state else { return }
        buttonStates[button] = state
        retargetButtons()
    }

    /// Push along each cap's press (negative = out of the body), in model units: a small offset
    /// keeps the caps visible against the shell; hover lifts them a little past it, discreet as
    /// Device Hub. A closed device seen edge-on shows
    /// the caps barely.
    /// Slid out, a cap still touches the body: a longer travel would leave a see-through line between them.
    static let buttonRestPush: Float = -0.025
    static let buttonRevealedPush: Float = -0.055

    private func buttonPush(for rig: FoldButtonRig) -> Float {
        switch buttonStates[rig.button] ?? .rest {
        case .rest: Self.buttonRestPush
        case .revealed: Self.buttonRevealedPush
        case .pressed: max(rig.pressDepth, 0.05)
        }
    }

    /// The middle of the box around `points`.
    private static func outlineCenter(_ points: [SIMD3<Float>]) -> SIMD3<Float> {
        guard let first = points.first else { return .zero }
        let lower = points.reduce(first) { simd_min($0, $1) }
        let upper = points.reduce(first) { simd_max($0, $1) }
        return (lower + upper) / 2
    }

    /// The model's front no longer faces the camera (within 5°).
    static func isTilted(_ pose: FoldPose) -> Bool {
        abs(pose.scene.act(SIMD3<Float>(0, 0, 1)).z) < Float(cos(5 * Double.pi / 180))
    }

    /// Places the caps at once (a model just shown), without the slide.
    private func placeButtons(_ renderer: FoldSceneRenderer) {
        buttonPushes = Dictionary(uniqueKeysWithValues: renderer.model.buttons.map { ($0.button, buttonPush(for: $0)) })
        buttonTargets = [:]
        renderer.setButtonPush(buttonPushes)
    }

    /// Slides the caps toward where their state and the hinge put them.
    private func retargetButtons() {
        guard let renderer else { return }
        for rig in renderer.model.buttons {
            buttonTargets[rig.button] = buttonPush(for: rig)
        }
        lastButtonTick = nil
        bump()
    }

    // MARK: Frame loop

    /// Called on every vsync while the 3D view is on screen. Re-derives the target (so a
    /// tuning edit can never be missed), advances the sweep, places a new video frame, and
    /// renders iff the scene revision moved since the last drawn frame; otherwise it is ~free.
    /// Draws the scene when it changed; true when a frame was presented. `inTransaction`: drawn
    /// now even unchanged, presented with the current Core Animation transaction (its view's first
    /// frame). A layer that `presentsWithTransaction` presents every frame that way.
    @discardableResult
    public func drawFrame(into layer: CAMetalLayer, now: CFTimeInterval, inTransaction: Bool = false) -> Bool {
        guard let renderer, viewSize.width >= 1, viewSize.height >= 1 else { return false }
        reconcile()
        guard var pose = displayed else { return false }
        if let shareAnimation {
            pose.foldTurnShare = shareAnimation.value(at: now)
            if shareAnimation.isFinished(at: now) { self.shareAnimation = nil }
            displayed = pose
            bump()
        }
        if let animation {
            let fraction = min(max((now - animation.start) / animation.duration, 0), 1)
            let eased = animation.followsHinge ? Self.easeOut(fraction) : Self.ease(fraction)
            pose = animation.from.interpolated(to: animation.to, fraction: eased)
            if fraction >= 1 {
                pose = animation.to
                self.animation = nil
            }
            displayed = pose
            bump()
        }
        if shakeRequested {
            shakeRequested = false
            shaking = FoldShake(start: now)
        }
        if let shaking {
            if shaking.isFinished(at: now) { self.shaking = nil }
            bump()
        }
        if let renderer = self.renderer, !buttonTargets.isEmpty {
            let delta = lastButtonTick.map { min(max(now - $0, 0), 0.05) } ?? 1.0 / 60.0
            lastButtonTick = now
            var moving = false
            for (button, target) in buttonTargets {
                let current = buttonPushes[button] ?? 0
                let next = current + (target - current) * Float(min(delta / 0.15, 1))
                if abs(target - next) < 0.001 { buttonPushes[button] = target }
                else { buttonPushes[button] = next; moving = true }
            }
            renderer.setButtonPush(buttonPushes)
            bump()
            if !moving { buttonTargets = [:]; lastButtonTick = nil }
        }
        ageTouch()
        uploadFrameIfNeeded(renderer, now: now)
        uploadCompanionIfNeeded(renderer, now: now)
        if case let .fadingIn(until) = phase, now >= until { phase = .threeD }
        guard revision != renderedRevision || inTransaction else { return false }
        // The view took a new size its layout has not handed over yet (or the other way round): a
        // frame now would be framed for one size and drawn at another. The last frame stays
        // (centered, at its own size) until both agree.
        let scale = layer.contentsScale
        guard abs(layer.drawableSize.width - viewSize.width * scale) <= 2 * scale,
              abs(layer.drawableSize.height - viewSize.height * scale) <= 2 * scale
        else { return false }
        let drawing = revision

        let framesEnd = framesAnimationEnd ? animation?.to : nil
        if let framesEnd { renderer.apply(framesEnd) }
        let framed = renderer.deviceOutline()
        renderer.apply(pose)
        guard var camera = FoldCamera.fitting(
            points: framed,
            viewSize: viewSize,
            contentRect: contentRect
        ) else {
            MirrorLog.fold.error("Fold mirror framing unavailable for the current pose")
            renderedRevision = drawing
            return false
        }
        // Framed where the animation ends, the camera keeps that distance (the device's size) but
        // follows the outline's center: a model turned about its hinge (closed, one panel) stays in
        // the middle instead of swinging around that edge.
        if framesEnd != nil {
            let shift = Self.outlineCenter(renderer.deviceOutline()) - Self.outlineCenter(framed)
            camera.position.x += shift.x
            camera.position.y += shift.y
        }
        let outline = renderer.deviceOutline().compactMap { camera.project($0, viewSize: viewSize) }
        if outline != drawnDeviceOutline { drawnDeviceOutline = outline }
        // A model tilted away from the camera (the tent's x 90°/y −150°, or turned by hand) splits
        // its edges in perspective: no 3D buttons then, for now; the menus
        // still offer them. Holding it in landscape only turns it in the view's plane.
        if animation != nil || shareAnimation != nil || isTurning || Self.isTilted(pose) {
            buttonAnchors = []
            buttonDeviceOutline = []
        } else {
            buttonDeviceOutline = outline
            let placements = renderer.buttonPlacements()
            if buttonVisibilityPose != pose || buttonVisibilityCamera != camera {
                visibleButtons = Set(placements.compactMap { placement in
                    let visible = stride(from: 0, to: placement.points.count, by: max(placement.points.count / 12, 1))
                        .contains { renderer.isUnobstructed(placement.points[$0], from: camera.position, margin: 0.2) }
                    return visible ? placement.button : nil
                })
                buttonVisibilityPose = pose
                buttonVisibilityCamera = camera
            }
            buttonAnchors = placements.compactMap { placement -> FoldButtonAnchor? in
                // Every button gets its hover and icon, in any pose; one the
                // body hides is pressed from its icon only, so its target never covers the screen.
                guard placement.button != .cameraControl,
                      let button = MirrorHardwareButton(rawValue: placement.button.rawValue),
                      let center = camera.project(placement.center, viewSize: viewSize),
                      // A few millimeters out (the scene is in meters): a whole unit along a cap facing
                      // the camera passed behind it and the cap lost its anchor (book pose).
                      let outer = camera.project(placement.center + placement.outward * 0.005, viewSize: viewSize)
                else {
                    MirrorLog.fold.debug("Fold button anchor dropped: not projected button=\(placement.button.rawValue, privacy: .private)")
                    return nil
                }
                let points = placement.points.compactMap { camera.project($0, viewSize: viewSize) }
                guard let first = points.first else { return nil }
                // The device's edges run along the view's axes as Device Hub draws its icons:
                // the cap's way out, snapped to the nearest one. A cap facing the camera (or away,
                // hidden by the body) projects too short to tell: the way from the device's middle
                // to the cap says which edge it is on instead.
                var way = CGVector(dx: outer.x - center.x, dy: outer.y - center.y)
                if hypot(way.dx, way.dy) < 1, !buttonDeviceOutline.isEmpty {
                    let middle = buttonDeviceOutline.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
                    way = CGVector(
                        dx: center.x - middle.x / CGFloat(buttonDeviceOutline.count),
                        dy: center.y - middle.y / CGFloat(buttonDeviceOutline.count)
                    )
                }
                guard hypot(way.dx, way.dy) > 0.01 else {
                    MirrorLog.fold.debug("Fold button anchor dropped: no way out button=\(placement.button.rawValue, privacy: .private)")
                    return nil
                }
                let snapped = abs(way.dx) >= abs(way.dy)
                    ? CGVector(dx: way.dx > 0 ? 1 : -1, dy: 0)
                    : CGVector(dx: 0, dy: way.dy > 0 ? 1 : -1)
                let minX = points.reduce(first.x) { min($0, $1.x) }
                let maxX = points.reduce(first.x) { max($0, $1.x) }
                let minY = points.reduce(first.y) { min($0, $1.y) }
                let maxY = points.reduce(first.y) { max($0, $1.y) }
                let bounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                    .insetBy(dx: -4, dy: -4)
                return FoldButtonAnchor(id: placement.button, button: button, cluster: placement.cluster,
                                        rect: bounds, outward: snapped,
                                        isCapVisible: visibleButtons.contains(placement.button))
            }
        }
        // The grip follows the still pose; the shake only wobbles the model under it.
        let grip = freeEdge.flatMap { Self.edgeGrip(renderer, edge: $0, camera: camera, viewSize: viewSize) }
        if grip != edgeGrip {
            edgeGrip = grip
            MirrorLog.fold.debug(
                "Fold grip placed hinge=\(pose.hingeAngle, privacy: .public) edge=\(grip.map { "\(Int($0.edge.x)),\(Int($0.edge.y))" } ?? "none", privacy: .private) anchor=\(grip.map { "\(Int($0.anchor.x)),\(Int($0.anchor.y))" } ?? "none", privacy: .private) rightHalf=\(grip.map { "\(Int($0.rightHalf.dx)),\(Int($0.rightHalf.dy))" } ?? "none", privacy: .private)"
            )
        }
        if let shaking {
            renderer.applyShake(shaking.offset(at: now))
        }
        // No drawable this tick (all in flight): the revision stays unrendered for the next one.
        guard let drawable = layer.nextDrawable() else { return false }
        do {
            let encodeStart = CACurrentMediaTime()
            try renderer.render(camera: camera, into: drawable, inTransaction: inTransaction || layer.presentsWithTransaction)
            frameCost.record(cpuMilliseconds: (CACurrentMediaTime() - encodeStart) * 1_000)
            renderedCamera = camera
            renderedRevision = drawing
            drawnPose = pose
            onDrawn?(pose)
            // One line per rendered frame (debug): render cadence, the model's hinge against the
            // commanded one, and whether new video came in, to measure stutter while folding.
            MirrorLog.fold.debug(
                "Fold mirror rendered at=\(now, privacy: .public) hinge=\(pose.hingeAngle, privacy: .public) target=\(self.displayed?.hingeAngle ?? -1, privacy: .public) video=\(self.placedVideoFrame, privacy: .public) videoPanel=\(self.shownPanel.map { "\($0)" } ?? "none", privacy: .private) companion=\(self.placedCompanionFrame.map { "\($0)" } ?? "none", privacy: .private)"
            )
            placedVideoFrame = false
            placedCompanionFrame = nil
        } catch {
            MirrorLog.fold.error(
                "Fold mirror render failed error=\(error: error)"
            )
            renderedRevision = drawing
            return false
        }
        // Live, the first picture lights the model; at rest offline it fades in dark.
        if phase == .preparing, shownPanel != nil || restsOffline {
            phase = .fadingIn(until: now + Self.fadeDuration)
            threeDOpacity = 1
            waitingForThreeD = false
        }
        return true
    }

    private func uploadFrameIfNeeded(_ renderer: FoldSceneRenderer, now: CFTimeInterval) {
        if latestFrameIsKept {
            uploadKeptFrameIfNeeded(renderer)
            return
        }
        guard frameDirty, !awaitsGeometry, let frame = latestFrame, let geometry,
              let panel = geometry.foldPanel
        else { return }
        // A frame belongs to the geometry of its size: until the new panel's geometry arrives,
        // the previous picture stays on the previous panel.
        let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame)
        guard FoldPresentation.frame(width: width, height: height, pictures: geometry.pixelWidth, geometry.pixelHeight) else {
            if heldSince == nil {
                MirrorLog.fold.debug(
                    "Fold mirror holding frame=\(width, privacy: .public)x\(height, privacy: .public) until geometry matches"
                )
            }
            if let heldSince {
                if now - heldSince > 1.5 {
                    self.heldSince = nil
                    MirrorLog.fold.info(
                        "Fold frame does not match geometry; refreshing geometry frame=\(width, privacy: .public)x\(height, privacy: .public) geometry=\(geometry.pixelWidth, privacy: .public)x\(geometry.pixelHeight, privacy: .public)"
                    )
                    onStaleGeometry?()
                }
            } else {
                heldSince = now
            }
            return
        }
        heldSince = nil
        frameDirty = false
        if shownPanel != panel {
            MirrorLog.fold.debug("Fold mirror shows panel=\(String(describing: panel), privacy: .private)")
            // The panel it replaces keeps its picture while it still draws, as Device Hub shows
            // both through a fold; it goes dark once it stops (`uploadCompanionIfNeeded`).
            if let shownPanel {
                companionPanel = shownPanel
                companionDrewAt = now
            }
            if companionPanel == panel { companionPanel = nil }
            shownPanel = panel
        }
        showsCachedFrame = false
        cachedFrameIsOverdue = false
        let frameRotation = latestFrameRotation ?? geometry.contentRotation
        shownFrameRotation = frameRotation
        shownPicture = frame
        shownPictureRotation = frameRotation
        renderer.show(
            frame,
            on: panel,
            // The reported turn brings the upright frame to the panel; an iOS frame under an
            // upside-down interface is its native buffer, turned back as it is written.
            rotation: FoldPresentation.textureRotation(
                panel: panel,
                contentRotation: frameRotation,
                device: renderer.model.device
            ),
            pictureIsHalfTurned: FoldPresentation.pictureIsHalfTurned(
                contentRotation: frameRotation,
                device: renderer.model.device
            ),
            highlights: highlights,
            // The pointer is the ring under the finger (`MirrorTouchPointer`): only the trail.
            touches: (touch.isEmpty ? [] : [TouchTrailMoment(trail: touch, time: MirrorTouchClock.now, drawsRing: false)])
                // Remote touches (CLI, MCP, another mirror): a client's cursor is drawn over the view
                // (`RemoteTouchCursorLayer`); one without an author keeps its ring.
                + stream.remoteTouches.coloredMoments(at: MirrorTouchClock.now),
            visualEffect: ScreenVisionEffect(visualEffect)
        )
        placedVideoFrame = true
        bump()
    }

    /// The kept picture again on the panel it was shown on: out of focus once overdue, else with
    /// the view's effect; a live frame replaces it in `uploadFrameIfNeeded`.
    private func uploadKeptFrameIfNeeded(_ renderer: FoldSceneRenderer) {
        guard frameDirty, let frame = latestFrame, let panel = shownPanel,
              let contentRotation = latestFrameRotation ?? geometry?.contentRotation
        else { return }
        frameDirty = false
        renderer.show(
            frame,
            on: panel,
            rotation: FoldPresentation.textureRotation(
                panel: panel,
                contentRotation: contentRotation,
                device: renderer.model.device
            ),
            pictureIsHalfTurned: FoldPresentation.pictureIsHalfTurned(
                contentRotation: contentRotation,
                device: renderer.model.device
            ),
            visualEffect: ScreenVisionEffect(cachedFrameIsOverdue ? .pausedMirror : visualEffect)
        )
        bump()
    }

    /// The companion stream's picture goes on the panel of its buffer's shape, normally the one
    /// that is not lit; how it turns onto the panel is the device's (`pictureRotation`).
    private func uploadCompanionIfNeeded(_ renderer: FoldSceneRenderer, now: CFTimeInterval) {
        if companionDirty, let frame = companionFrame,
           let lit = geometry?.foldPanel ?? shownPanel
        {
            companionDirty = false
            let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame)
            // A panel is known by its buffer's shape: right after the daemon switches the lit
            // panel, its companion is the panel this geometry still calls lit, and it belongs there,
            // not on the other one.
            let isLitPanel = geometry.map { geometry in
                FoldPresentation.frame(width: width, height: height, pictures: geometry.pixelWidth, geometry.pixelHeight)
                    || FoldPresentation.frame(width: width, height: height, pictures: geometry.pixelHeight, geometry.pixelWidth)
            } ?? false
            let other: FoldPanel = lit == .inner ? .cover : .inner
            let panel = isLitPanel ? lit : other
            renderer.show(
                frame,
                on: panel,
                rotation: FoldPresentation.pictureRotation(
                    panel: panel,
                    width: width,
                    height: height,
                    reportedContentRotation: panel == geometry?.foldPanel ? geometry?.contentRotation : nil,
                    device: renderer.model.device
                ),
                visualEffect: ScreenVisionEffect(visualEffect)
            )
            if companionPanel != panel {
                MirrorLog.fold.debug("Fold mirror companion panel=\(String(describing: panel), privacy: .private)")
            }
            companionPanel = panel
            companionDrewAt = now
            placedCompanionFrame = panel
            bump()
        }
        if let companionPanel, FoldPresentation.blanksIdleCompanion(
            companionPanel,
            shown: shownPanel,
            litByFold: fold?.panel,
            hingeAngle: fold?.hingeAngleDegrees ?? displayed?.hingeAngle,
            idleSeconds: now - companionDrewAt,
            idleLimit: Self.companionIdleDuration
        ) {
            MirrorLog.fold.debug("Fold mirror blanks idle companion panel=\(String(describing: companionPanel), privacy: .private)")
            renderer.blank(companionPanel)
            self.companionPanel = nil
            companionFrame = nil
            bump()
        }
    }

    /// As long as the daemon keeps a quiet companion panel's sequence (`IOSSimulatorCompanionTrack`).
    public static let companionIdleDuration: CFTimeInterval = 1.5

    // MARK: Input

    /// The upright normalized device point under a view point, or nil off the lit screen (the
    /// other panel, the frame, the background).
    /// The touch ring as the lit screen is projected around a view point now (tilt, distance,
    /// turn): the transform taking a circle of diameter 1 to the ring's shape in view points,
    /// y down, so the pointer flattens and leans as the drawn trail does. It is the inverse of
    /// the view→device mapping's local derivative, probed 3 points around; nil off the screen.
    public func touchRingViewShape(at point: CGPoint) -> CGAffineTransform? {
        guard let frame = latestFrame, let center = normalizedDevicePoint(atViewPoint: point) else { return nil }
        let width = Double(CVPixelBufferGetWidth(frame))
        let height = Double(CVPixelBufferGetHeight(frame))
        let probe = 3.0
        func pixels(_ dx: Double, _ dy: Double) -> CGPoint? {
            normalizedDevicePoint(atViewPoint: CGPoint(x: point.x + dx, y: point.y + dy))
                .map { CGPoint(x: $0.x * width, y: $0.y * height) }
        }
        let c = CGPoint(x: center.x * width, y: center.y * height)
        // Device pixels per view point along a view axis: central where both sides are on the
        // screen, one-sided at its edge or the hinge.
        func derivative(_ plus: CGPoint?, _ minus: CGPoint?) -> CGVector? {
            switch (plus, minus) {
            case let (p?, m?): CGVector(dx: (p.x - m.x) / (2 * probe), dy: (p.y - m.y) / (2 * probe))
            case let (p?, nil): CGVector(dx: (p.x - c.x) / probe, dy: (p.y - c.y) / probe)
            case let (nil, m?): CGVector(dx: (c.x - m.x) / probe, dy: (c.y - m.y) / probe)
            case (nil, nil): nil
            }
        }
        guard let alongX = derivative(pixels(probe, 0), pixels(-probe, 0)),
              let alongY = derivative(pixels(0, probe), pixels(0, -probe))
        else { return nil }
        let viewToDevice = CGAffineTransform(a: alongX.dx, b: alongX.dy, c: alongY.dx, d: alongY.dy, tx: 0, ty: 0)
        guard abs(viewToDevice.a * viewToDevice.d - viewToDevice.b * viewToDevice.c) > 1e-9 else { return nil }
        let ringPixels = TouchTrail.ringDiameter * TouchTrail.unit(width: width, height: height)
        return CGAffineTransform(scaleX: ringPixels, y: ringPixels).concatenating(viewToDevice.inverted())
    }

    /// The whole body's bounds as last drawn, in view points: the screens' outline
    /// (`buttonDeviceOutline`) leaves the body's edges out. Costly (every vertex): for a fit
    /// once the model has stopped, not per frame.
    public func drawnBodyBounds() -> CGRect? {
        guard isThreeDMounted, let renderer, let renderedCamera else { return nil }
        let points = renderer.bodyOutline().compactMap { renderedCamera.project($0, viewSize: viewSize) }
        guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(), let maxY = points.map(\.y).max(),
              maxX - minX > 1, maxY - minY > 1
        else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public func normalizedDevicePoint(atViewPoint point: CGPoint) -> CGPoint? {
        guard isThreeDMounted, let renderer, let renderedCamera, let geometry,
              let panel = geometry.foldPanel, panel == shownPanel
        else { return nil }
        guard let texturePoint = renderer.texturePoint(
            at: point,
            camera: renderedCamera,
            viewSize: viewSize,
            panel: panel
        ) else { return nil }
        return FoldPresentation.framePoint(
            forTexturePoint: texturePoint,
            rotation: FoldPresentation.textureRotation(
                panel: panel,
                contentRotation: shownFrameRotation ?? geometry.contentRotation,
                device: renderer.model.device
            )
        )
    }

    /// The lit screen's own width / height, upright (the screen geometry's viewport, the shape the
    /// CLI/MCP lays multi-finger gestures on); nil before the geometry is in. Never the projection:
    /// a tilted or turned model distorts it.
    public var screenAspectRatio: Double? {
        guard let geometry, geometry.viewportWidth > 0, geometry.viewportHeight > 0 else { return nil }
        return geometry.viewportWidth / geometry.viewportHeight
    }

    /// Where an upright normalized device point shows in the view on the lit screen now, or nil
    /// when that screen is not shown or the point is hidden behind the model (the other half).
    /// The inverse of `normalizedDevicePoint(atViewPoint:)`: a remote touch's name follows it.
    public func viewPoint(forNormalizedDevicePoint point: CGPoint) -> CGPoint? {
        guard isThreeDMounted, let renderer, let renderedCamera, let geometry,
              let panel = geometry.foldPanel, panel == shownPanel
        else { return nil }
        let texturePoint = FoldPresentation.texturePoint(
            forFramePoint: point,
            rotation: FoldPresentation.textureRotation(
                panel: panel,
                contentRotation: shownFrameRotation ?? geometry.contentRotation,
                device: renderer.model.device
            )
        )
        guard let position = renderer.scenePoint(forTexturePoint: texturePoint, panel: panel),
              let view = renderedCamera.project(position, viewSize: viewSize),
              // Seen only when the ray back from the view lands on the same spot of the screen.
              let hit = renderer.texturePoint(at: view, camera: renderedCamera, viewSize: viewSize, panel: panel),
              hypot(hit.x - texturePoint.x, hit.y - texturePoint.y) < 0.03
        else { return nil }
        return view
    }

    /// The lit screen's outline in the view now: `points` (upright normalized device points along
    /// its edge, in order) projected without an occlusion test, so it is cheap enough per touch.
    /// Empty when no 3D screen shows.
    public func screenOutline(throughNormalizedDevicePoints points: [CGPoint]) -> [CGPoint] {
        guard isThreeDMounted, let renderer, let renderedCamera, let geometry,
              let panel = geometry.foldPanel, panel == shownPanel
        else { return [] }
        let rotation = FoldPresentation.textureRotation(
            panel: panel,
            contentRotation: shownFrameRotation ?? geometry.contentRotation,
            device: renderer.model.device
        )
        let texturePoints = points.map { FoldPresentation.texturePoint(forFramePoint: $0, rotation: rotation) }
        return renderer.outlineScenePoints(forTexturePoints: texturePoints, panel: panel)
            .compactMap { renderedCamera.project($0, viewSize: viewSize) }
    }

    // MARK: Turn by hand

    public enum TurnInput: Sendable {
        case pan
        case roll
    }

    /// A drag on the background or the trackpad's rotate starts turning the model where it is
    /// shown now. False when the model is not shown.
    public func beginTurn(_ input: TurnInput) -> Bool {
        guard renderer != nil, let pose = displayed else { return false }
        if turn == nil {
            animation = nil
            shareAnimation = nil
            turn = FoldTurn(start: pose.scene)
            isTurning = true
            MirrorLog.fold.debug("Fold turn began hinge=\(pose.hingeAngle, privacy: .public)")
        }
        switch input {
        case .pan: turn?.panning = true
        case .roll: turn?.rolling = true
        }
        return true
    }

    /// The hand moved: `pan` from where the drag began, `roll` degrees counterclockwise.
    public func turned(pan: CGSize? = nil, roll: Double? = nil) {
        guard var turn, var pose = displayed else { return }
        if let pan { turn.pan = pan }
        if let roll { turn.roll = roll }
        self.turn = turn
        pose.scene = turn.scene
        guard pose != displayed else { return }
        displayed = pose
        bump()
    }

    /// One input let go. Once both have, the model goes to the nearest official placement,
    /// returned for the device to be held that way; the hinge stays where it is.
    public func endTurn(_ input: TurnInput) -> FoldTurnSnap? {
        guard var turn else { return nil }
        switch input {
        case .pan: turn.panning = false
        case .roll: turn.rolling = false
        }
        guard !turn.panning, !turn.rolling else {
            self.turn = turn
            return nil
        }
        self.turn = nil
        isTurning = false
        guard let pose = displayed else { return nil }
        let panel = geometry?.foldPanel ?? shownPanel ?? fold?.panel
        let facing = renderer.flatMap { renderer in
            panel.map { Self.screenShowing(renderer, panel: $0, viewSize: viewSize, contentRect: contentRect) }
        }
        let snap = FoldTurnSnap.nearest(
            to: pose,
            rotations: { [tuning] in tuning.placement(for: $0, holding: $1) },
            scene: { [tuning] in tuning.scene(for: $0, holding: $1) },
            current: (placementPose, fold?.physicalOrientation ?? geometry?.physicalOrientation, fixedHalf),
            litPanel: panel,
            showsScreen: { candidate in facing?(candidate) ?? true }
        )
        // The next frame applies the displayed pose again.
        renderer?.apply(pose)
        bump()
        MirrorLog.fold.debug(
            "Fold turn ended pan=\(Int(turn.pan.width), privacy: .public),\(Int(turn.pan.height), privacy: .public) roll=\(Int(turn.roll), privacy: .public) placement=\(snap?.placement.rawValue ?? "none", privacy: .private) orientation=\(snap?.orientation ?? "none", privacy: .private) half=\(snap?.fixedHalf?.rawValue ?? "auto", privacy: .private) degrees=\(snap?.degrees ?? -1, privacy: .public)"
        )
        return snap
    }

    /// Whether a pose shows `panel`'s screen as drawn: at least half of a grid of points on it
    /// face the camera by `screenFacingCosine` and are the first thing of the device the camera
    /// sees there (the click mapping's own hit test, so the other half folded in front hides
    /// them). The inner screen bends with the hinge, so its points are taken one by one.
    private static func screenShowing(
        _ renderer: FoldSceneRenderer,
        panel: FoldPanel,
        viewSize: CGSize,
        contentRect: CGRect?
    ) -> (FoldPose) -> Bool {
        let steps: [CGFloat] = [1.0 / 6, 0.5, 5.0 / 6]
        let samples = steps.flatMap { y in steps.map { x in CGPoint(x: x, y: y) } }
        // Any size frames the model the same way; before layout, a square stands in.
        let size = viewSize.width >= 1 && viewSize.height >= 1 ? viewSize : CGSize(width: 1_000, height: 1_000)
        func normal(at point: CGPoint) -> SIMD3<Float>? {
            let step = 0.05
            guard let origin = renderer.scenePoint(forTexturePoint: point, panel: panel),
                  let across = renderer.scenePoint(forTexturePoint: CGPoint(x: point.x + step, y: point.y), panel: panel),
                  let down = renderer.scenePoint(forTexturePoint: CGPoint(x: point.x, y: point.y + step), panel: panel)
            else { return nil }
            return simd_normalize(simd_cross(across - origin, down - origin))
        }
        // Which way the texture's winding points out of the screen: the panel's rest pose faces
        // the camera (+z).
        renderer.apply(FoldPose(
            hingeAngle: panel == .inner ? 180 : 0,
            scene: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1),
            foldTurnShare: 0
        ))
        let outward: Float = (normal(at: CGPoint(x: 0.5, y: 0.5))?.z ?? 1) < 0 ? -1 : 1
        return { pose in
            renderer.apply(pose)
            guard let camera = FoldCamera.fitting(points: renderer.deviceOutline(), viewSize: size, contentRect: contentRect)
            else { return false }
            let seen = samples.filter { point in
                guard let position = renderer.scenePoint(forTexturePoint: point, panel: panel),
                      let normal = normal(at: point),
                      simd_dot(normal * outward, simd_normalize(camera.position - position)) >= screenFacingCosine,
                      let view = camera.project(position, viewSize: size),
                      let hit = renderer.texturePoint(at: view, camera: camera, viewSize: size, panel: panel)
                else { return false }
                return hypot(hit.x - point.x, hit.y - point.y) < 0.03
            }
            return seen.count * 2 >= samples.count
        }
    }

    /// About 75° off the line of sight at most: an open V shows both halves of the inner
    /// screen, each turned well away from the camera.
    public static let screenFacingCosine: Float = 0.26

    /// Lets the target take over again (after the snap's choices are in).
    public func settleTurn() {
        reconcile()
        bump()
    }

    /// A new hand on the device (a pose chosen, the grip grabbed) ends a turn whose let-go never
    /// came (a gesture the system cancelled), so the model follows the device again.
    public func cancelTurn() {
        guard let turn else { return }
        MirrorLog.fold.info(
            "Fold turn dropped without a let-go panning=\(turn.panning, privacy: .public) rolling=\(turn.rolling, privacy: .public)"
        )
        self.turn = nil
        isTurning = false
        reconcile()
        bump()
    }

    // MARK: Edge grip

    /// The grip is grabbed: records where the free edge lands at every whole hinge degree, in
    /// the placement the drag keeps (the model refitted at each angle, as it will be drawn), so
    /// the drag can put the edge under the pointer. False when the model is not shown.
    public func beginEdgeDrag() -> Bool {
        guard let renderer, let freeEdge, let pose = displayed, let start = edgeGrip?.edge else { return false }
        let began = CACurrentMediaTime()
        let samples = (0 ... 180).map { degree -> CGPoint? in
            let angle = Double(degree)
            renderer.apply(FoldPose(
                hingeAngle: angle,
                scene: pose.scene,
                foldTurnShare: Self.foldTurnShare(
                    fixedHalf: fixedHalf,
                    hingeAngle: angle,
                    placement: placementPose,
                    holding: placementHolding
                )
            ))
            guard let camera = FoldCamera.fitting(
                points: renderer.deviceOutline(),
                viewSize: viewSize,
                contentRect: contentRect
            ) else { return nil }
            return renderer.scenePoint(forTexturePoint: freeEdge.middle, panel: .inner)
                .flatMap { camera.project($0, viewSize: viewSize) }
        }
        // The next frame applies the displayed pose again.
        renderer.apply(pose)
        bump()
        edgeDrag = FoldEdgeDrag(start: start, samples: samples, angle: pose.hingeAngle)
        MirrorLog.fold.debug(
            "Fold grip drag began hinge=\(pose.hingeAngle, privacy: .public) tableMs=\(Int((CACurrentMediaTime() - began) * 1_000), privacy: .public)"
        )
        return true
    }

    /// The hinge angle that puts the free edge under the pointer, `translation` away from where
    /// the edge was grabbed.
    public func hingeAngle(forEdgeDraggedBy translation: CGSize) -> Double? {
        guard var drag = edgeDrag else { return nil }
        let target = CGPoint(x: drag.start.x + translation.width, y: drag.start.y + translation.height)
        let angle = drag.move(to: target)
        edgeDrag = drag
        return angle
    }

    public func endEdgeDrag() {
        edgeDrag = nil
    }

    /// The turning half's free edge on both screens: of the inner screen's four side middles,
    /// the one that moves most between flat and closed (the clip keeps the other half still);
    /// on the cover (the turning half's outer face), the side middle nearest it.
    private static func freeEdge(_ renderer: FoldSceneRenderer) -> FoldFreeEdge? {
        let inset = 0.01
        let middles = [
            CGPoint(x: inset, y: 0.5), CGPoint(x: 1 - inset, y: 0.5),
            CGPoint(x: 0.5, y: inset), CGPoint(x: 0.5, y: 1 - inset),
        ]
        func positions(at angle: Double, panel: FoldPanel) -> [SIMD3<Float>?] {
            renderer.apply(FoldPose(hingeAngle: angle, scene: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), foldTurnShare: 0))
            return middles.map { renderer.scenePoint(forTexturePoint: $0, panel: panel) }
        }
        let closed = positions(at: 0, panel: .inner), flat = positions(at: 180, panel: .inner)
        let moves = zip(flat, closed).map { a, b in a.flatMap { a in b.map { simd_distance(a, $0) } } ?? -1 }
        guard let inner = moves.indices.max(by: { moves[$0] < moves[$1] }), moves[inner] > 0,
              let innerEdge = flat[inner]
        else {
            MirrorLog.fold.error("Fold grip found no free edge on the inner screen")
            return nil
        }
        let cover = positions(at: 180, panel: .cover)
        let gaps = cover.map { $0.map { simd_distance($0, innerEdge) } ?? .infinity }
        guard let coverSide = gaps.indices.min(by: { gaps[$0] < gaps[$1] }), gaps[coverSide].isFinite else {
            MirrorLog.fold.error("Fold grip found no free edge on the cover screen")
            return nil
        }
        // The body past each screen's edge, measured flat across the turning half.
        guard let center = renderer.scenePoint(forTexturePoint: CGPoint(x: 0.5, y: 0.5), panel: .inner),
              let coverEdge = cover[coverSide]
        else { return nil }
        let across = simd_normalize(innerEdge - center)
        let reach = renderer.bodyOutline().map { simd_dot($0, across) }.max() ?? simd_dot(innerEdge, across)
        let middle = middles[inner]
        let alongX = middle.x == 0.5
        return FoldFreeEdge(
            middle: middle,
            start: alongX ? CGPoint(x: 0.25, y: middle.y) : CGPoint(x: middle.x, y: 0.25),
            end: alongX ? CGPoint(x: 0.75, y: middle.y) : CGPoint(x: middle.x, y: 0.75),
            cover: middles[coverSide],
            innerFrame: max(reach - simd_dot(innerEdge, across), 0),
            coverFrame: max(reach - simd_dot(coverEdge, across), 0)
        )
    }

    /// The grip's place for the drawn pose, worked out in 3D and projected like the model: on
    /// the body's outline at the free edge (between its two faces), a few points further out in
    /// the turning half's plane, so it rides the edge as Bitrig's does (face on, just past the
    /// edge; edge on, on the edge itself) and never jumps sides.
    private static func edgeGrip(
        _ renderer: FoldSceneRenderer,
        edge: FoldFreeEdge,
        camera: FoldCamera,
        viewSize: CGSize
    ) -> FoldEdgeGrip? {
        func scene(_ texture: CGPoint, _ panel: FoldPanel = .inner) -> SIMD3<Float>? {
            renderer.scenePoint(forTexturePoint: texture, panel: panel)
        }
        guard let center = scene(CGPoint(x: 0.5, y: 0.5)), let inner = scene(edge.middle),
              let cover = scene(edge.cover, .cover),
              let start = scene(edge.start).flatMap({ camera.project($0, viewSize: viewSize) }),
              let end = scene(edge.end).flatMap({ camera.project($0, viewSize: viewSize) }),
              let middle = camera.project(inner, viewSize: viewSize),
              let hinge = camera.project(center, viewSize: viewSize),
              let still = scene(CGPoint(x: 1 - edge.middle.x, y: 1 - edge.middle.y))
                  .flatMap({ camera.project($0, viewSize: viewSize) })
        else { return nil }
        let across = simd_normalize(inner - center)
        let outline = (inner + across * edge.innerFrame + cover + across * edge.coverFrame) / 2
        let depth = camera.position.z - outline.z
        guard depth > 0 else { return nil }
        let pointsPerUnit = FoldCamera.focalLength(viewHeight: viewSize.height) / depth
        guard let anchor = camera.project(outline + across * (gripOffsetPoints / pointsPerUnit), viewSize: viewSize)
        else { return nil }
        return FoldEdgeGrip(
            edge: middle,
            anchor: anchor,
            along: CGVector(dx: end.x - start.x, dy: end.y - start.y),
            rightHalf: CGVector(dx: still.x - hinge.x, dy: still.y - hinge.y)
        )
    }

    /// How far past the edge's outline the grip's center rides, face on: half the grip and a
    /// little air.
    private static let gripOffsetPoints: Float = 14

    // MARK: Capture

    /// The device as the 3D mirror shows it now, held still (no sweep, no shake), for a
    /// capture's frame: about `longSide` pixels tall or wide, transparent around the model, with
    /// everything needed to place the model the same way again.
    public func snapshot(longSide: Int) async -> (image: CGImage, scene: FoldCaptureScene)? {
        guard isThreeDMounted, let renderer, let pose = animation?.to ?? displayed,
              let scene = captureScene(pose, device: renderer.model.device)
        else { return nil }
        renderer.apply(pose)
        defer { bump() }
        do {
            // The screens fill about 76% of the square's long side after `fitting`'s margin.
            let side = min(Int(Double(longSide) * 1.3), 8_192)
            guard let image = try await renderer.image(side: side, padding: side / 40) else { return nil }
            return (image, scene)
        } catch {
            MirrorLog.fold.error(
                "Fold mirror snapshot failed error=\(error: error)"
            )
            return nil
        }
    }

    private func captureScene(_ pose: FoldPose, device: FoldDeviceModel) -> FoldCaptureScene? {
        guard let (_, poseKey) = target() else { return nil }
        let rotation = tuning.placement(for: poseKey, holding: placementHolding)
        let holding = geometry.flatMap { geometry in
            geometry.foldPanel.map {
                FoldPresentation.interfaceOrientation(panel: $0, contentRotation: geometry.contentRotation, device: device)
            }
        } ?? fold?.physicalOrientation
        let vector = pose.scene.vector
        return FoldCaptureScene(
            hingeAngle: pose.hingeAngle,
            placementPose: poseKey,
            rotationX: rotation.x,
            rotationY: rotation.y,
            rotationZ: holding.flatMap(FoldSceneRotation.screenAngle) ?? 0,
            holding: holding,
            fixedHalf: effectiveFixedHalf,
            fixedHalfChosen: fixedHalf != nil,
            foldTurnShare: pose.foldTurnShare,
            quaternion: [vector.x, vector.y, vector.z, vector.w],
            litPanel: geometry?.foldPanel ?? shownPanel,
            contentRotation: geometry?.contentRotation
        )
    }

    /// The daemon's hinge sweep curve (`IOSHostFoldController.moveHinge`).
    nonisolated private static func easeOut(_ t: Double) -> Double {
        1 - pow(1 - t, 3)
    }

    nonisolated private static func ease(_ t: Double) -> Double {
        t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }
}

/// Everything that placed the 3D model in a capture, so it can be posed the same way again.
/// Angles in degrees; the scene turns X, then Y, after the turn about the view axis (Z) that
/// holds the device the way its screen is drawn (`FoldSceneRotation`).
public struct FoldCaptureScene: Hashable, Codable, Sendable {
    /// The model's hinge: 180 flat open, 0 closed.
    public let hingeAngle: Double
    /// The pose whose placement (tuning) was used.
    public let placementPose: FoldPoseName
    public let rotationX: Double
    public let rotationY: Double
    public let rotationZ: Double
    /// The orientation the model held the device in (`DevicePhysicalOrientation` raw value).
    public let holding: String?
    /// The half that stayed still, and whether the person chose it (else the hinge did).
    public let fixedHalf: FoldReferenceHalf
    public let fixedHalfChosen: Bool
    public let foldTurnShare: Double
    /// The scene rotation exactly as rendered (x, y, z, w).
    public let quaternion: [Float]
    /// The panel that was lit and how its picture was turned onto it.
    public let litPanel: FoldPanel?
    public let contentRotation: ScreenContentRotation?
}

/// Rolling cost of the 3D mirror's frames, logged periodically (CPU encode on the main thread;
/// the GPU work is RealityKit's and the screen write's).
struct FoldFrameCost {
    private var samples: [Double] = []

    mutating func record(cpuMilliseconds: Double) {
        samples.append(cpuMilliseconds)
        guard samples.count >= 300 else { return }
        let sorted = samples.sorted()
        let average = sorted.reduce(0, +) / Double(sorted.count)
        let p95 = sorted[Int(Double(sorted.count - 1) * 0.95)]
        MirrorLog.fold.debug(
            "Fold mirror frames=\(sorted.count, privacy: .public) cpuMsAvg=\((average * 100).rounded() / 100, privacy: .public) cpuMsP95=\((p95 * 100).rounded() / 100, privacy: .public) footprintMB=\(Self.footprintMegabytes(), privacy: .public)"
        )
        samples.removeAll(keepingCapacity: true)
    }

    static func footprintMegabytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / 1_048_576)
    }
}

/// Applies finish changes one at a time and ends in the last one asked for: a request while one
/// runs replaces any waiting one, and runs once the running one finished.
@MainActor
public final class FoldFinishPump {
    private var running = false
    private var waiting: (FoldShellColor, (FoldShellColor) async -> Void)?

    public init() {}

    public func request(_ shell: FoldShellColor, apply: @escaping (FoldShellColor) async -> Void) {
        waiting = (shell, apply)
        guard !running else { return }
        running = true
        Task { [weak self] in
            while let (shell, apply) = self?.takeWaiting() {
                await apply(shell)
            }
        }
    }

    private func takeWaiting() -> (FoldShellColor, (FoldShellColor) async -> Void)? {
        guard let next = waiting else {
            running = false
            return nil
        }
        waiting = nil
        return next
    }
}

public struct FoldButtonAnchor: Equatable, Identifiable {
    public let id: FoldButton
    public let button: MirrorHardwareButton
    public let cluster: Int
    public let rect: CGRect
    public let outward: CGVector
    /// The cap shows in this pose; a hidden one keeps its hover and icon but no target.
    public let isCapVisible: Bool
}
