import TrailLogging
import CoreGraphics
import Foundation
import Observation
import TrailClient
import TrailMedia

/// What the fold driver reads and changes on the device: the fold, a pose change and the screen
/// geometry. Trail Desktop reaches them through the local daemon, Trail Remote through the paired
/// Mac. Explicit only: no client folds a device implicitly.
public protocol FoldDeviceServicing: Sendable {
    func deviceFold(deviceID: String) async throws -> MirrorDeviceFold
    /// The daemon decides how the device ends up held (the tent and the laptop turn to their own
    /// orientation; every other pose keeps it), and waits a little past a late panel.
    func changeDevicePose(deviceID: String, pose: FoldPoseName) async throws -> MirrorDeviceFold
    func screenInfo(deviceID: String) async throws -> MirrorScreenGeometry
    /// The device's fold as the daemon pushes it (`/v0/observations`, topic `fold`): the current
    /// reading, then every change, whoever caused it. The client reconnects and resubscribes on
    /// its own; a device that cannot be read is an unavailable reading, not the end of the stream.
    func observeDeviceFold(deviceID: String) -> AsyncThrowingStream<MirrorFoldObservation, any Error>
}

/// One message of a fold observation.
public enum MirrorFoldObservation: Sendable {
    case available(MirrorDeviceFold)
    /// No fold right now (device off, not foldable, no Session yet).
    case unavailable(TrailClientError)
    /// The connection to the daemon dropped and is being re-established; the fold shown may be old.
    case stale(TrailClientError)
}

extension FoldDeviceHost {
    public var canReadFold: Bool { acceptsFoldInput }
    public var shownDeviceTurns: Int? { nil }
    public func showsTurnItself(to orientation: DevicePhysicalOrientation) -> Bool { false }
    public func turnRefused(to orientation: DevicePhysicalOrientation, error: any Error) {}
}

/// The client around the driver: whether the device takes input, and its own input operations,
/// which a pose change runs as (one at a time, a failure presented the client's way).
@MainActor
public protocol FoldDeviceHost: AnyObject {
    /// The device's Session is ready for input.
    var acceptsFoldInput: Bool { get }
    /// The device's fold may be read now. A client that only watches (another one controls the
    /// device) still follows its fold; by default, whenever it takes input.
    var canReadFold: Bool { get }
    /// The client may turn this device (its platform has an orientation control).
    var canRotate: Bool { get }
    /// One of the client's input operations is in flight; its result is the reading to show, so
    /// no fold read races it.
    var isOperationInFlight: Bool { get }
    /// Runs `operation` as one of the client's input operations. `undo` runs when it fails or is
    /// cancelled, `completion` with its result when it succeeds. False when the client refuses it
    /// (another operation running, not ready).
    func runFoldOperation(
        _ operation: @escaping @Sendable () async throws -> MirrorDeviceFold,
        undo: @escaping @MainActor () -> Void,
        completion: @escaping @MainActor (MirrorDeviceFold) -> Void
    ) -> Bool
    /// Clockwise quarter turns the client shows the device at by its own reckoning (a physical
    /// Android device: the turn just asked, then its rotation lock, then how it is held); nil
    /// leaves the current turn to the fold and the screen geometry. By default nil.
    var shownDeviceTurns: Int? { get }
    /// A turn about to be sent. True when the client shows it itself at once (optimistic), so the
    /// driver neither holds the orientation nor turns the fold. By default false.
    func showsTurnItself(to orientation: DevicePhysicalOrientation) -> Bool
    /// The device refused a turn the driver sent, so the client can present the error and revert
    /// any orientation it holds itself.
    func turnRefused(to orientation: DevicePhysicalOrientation, error: any Error)
}

/// The fold of a foldable device as both clients drive it, one state machine for Trail Desktop and
/// Trail Remote: the fold shown (a pose starts on the click and its reading corrects it), live
/// hinge drives (slider, edge grip, fling and coast), turns by hand that let go to a placement and
/// an orientation, the rotate buttons, the reconciliation of the guest's hinge sensor with the
/// angle a drive left, the screen geometry re-read of a new stream epoch, and following the fold
/// (`FoldStateSource`). The 3D mirror (`mirror`) draws what it decides.
@MainActor
@Observable
public final class FoldDeviceDriver {
    public struct Timing: Sendable {
        /// How long the guest's hinge sensor keeps reporting the angle before a drive.
        public var driveReadingLag: Duration = .seconds(3)
        /// A coast's step: about a frame.
        public var coastStep: Duration = .milliseconds(8)

        public init(
            driveReadingLag: Duration = .seconds(3),
            coastStep: Duration = .milliseconds(8)
        ) {
            self.driveReadingLag = driveReadingLag
            self.coastStep = coastStep
        }
    }

    /// A reading this far from the angle a drive left is someone else turning the hinge.
    public static let driveReadingOffDegrees = 10.0

    public let deviceID: String
    /// The 3D mirror the driver feeds; idle on a device that does not fold.
    public let mirror: FoldMirrorController
    /// The fold of a foldable device; nil on a single-panel device or before the first read.
    public private(set) var fold: MirrorDeviceFold? {
        didSet {
            if let poses = fold?.supportedPoses, poses != supportedPoses { supportedPoses = poses }
            mirror.foldChanged(fold)
        }
    }
    /// The poses the daemon last said this foldable can hold; the pose pill offers only these.
    public private(set) var supportedPoses: [FoldPoseName] = []
    /// The 3D model the device is drawn on, picked by its hardware model
    /// (`FoldDeviceModel(hardwareModel:)`); nil keeps a foldable in the 2D mirror. Another model
    /// swaps the mirror's, or takes it back to 2D.
    public var foldModel: FoldDeviceModel? {
        didSet {
            guard foldModel != oldValue else { return }
            // Another hardware model: the mirror swaps its 3D model, or goes back to 2D.
            mirror.deactivate()
            if isFoldable { activateMirror() }
        }
    }
    /// The slider's angle while the hinge is being driven live; nil otherwise.
    public private(set) var hingeDriveAngle: Double?
    /// The orientation the rotate buttons last set, until the screen geometry reports it (a
    /// device without a fold tells its turn only there, a moment later).
    public private(set) var heldOrientation: DevicePhysicalOrientation?
    /// Whether the client shows the device and is active: the fold is followed only then.
    public var isActive = true
    /// The client the driver runs in; held weakly (the client owns the driver).
    @ObservationIgnored public weak var host: (any FoldDeviceHost)?

    private var geometry: MirrorScreenGeometry?
    private var refreshTask: Task<Void, Never>?
    /// Failed reads in a row: a read that fails (the guest still starting) is tried again after
    /// 1, 2, 4… seconds, up to 30, so the poses never stay unknown until the next event.
    private var failedRefreshes = 0
    private var geometryTask: Task<Void, Never>?
    @ObservationIgnored private var geometryGeneration: UInt64 = 0

    @ObservationIgnored private let service: any FoldDeviceServicing
    @ObservationIgnored private let stateSource: any FoldStateSource
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let uptime: @Sendable () -> Double
    @ObservationIgnored private var pump: FoldDrivePump?
    /// A slider drag in progress: the pump goes idle between its values, so the fold is read
    /// back only once the drag ends (a read per value floods the daemon).
    @ObservationIgnored private var hingeDragging = false
    /// The grip drag's last moments, for where letting go sends the hinge.
    @ObservationIgnored private var hingeFling = HingeFling()
    @ObservationIgnored private var coastTask: Task<Void, Never>?
    @ObservationIgnored private var reportedMissingModel = false
    /// The angle the last drive left the hinge at, until a reading moves away from it.
    @ObservationIgnored private var settledDriveAngle: Double?
    @ObservationIgnored private var settledDriveAt: ContinuousClock.Instant?

    /// `sender` carries the live drives (hinge, orientation) over the stream channel.
    public init(
        deviceID: String,
        service: any FoldDeviceServicing,
        mirror: FoldMirrorController,
        sender: @escaping FoldDrivePump.Sender,
        stateSource: any FoldStateSource = ObservedFoldStateSource(),
        timing: Timing = Timing(),
        uptime: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.deviceID = deviceID
        self.service = service
        self.mirror = mirror
        self.stateSource = stateSource
        self.timing = timing
        self.uptime = uptime
        pump = FoldDrivePump(
            sender: sender,
            onIdle: { [weak self] in self?.driveSettled() },
            onFailure: { [weak self] command, error in
                guard case let .orientation(orientation) = command else { return }
                self?.turnRefused(to: orientation, error: error)
            }
        )
    }

    /// Only a multi-panel display offers poses.
    public var isFoldable: Bool { geometry?.isFoldable == true }

    /// The screen geometry is being re-read for a new stream epoch.
    public var isRefreshingGeometry: Bool { geometryTask != nil }

    /// A fold read, or the wait before retrying a failed one, is in flight.
    var isReadingFold: Bool { refreshTask != nil }

    /// Whether a fold reading may run now: shown, ready, foldable, and nothing of the client's or
    /// the driver's own in flight (an operation, a geometry re-read, a read, a drive).
    public var acceptsFoldReading: Bool {
        isActive
            && isFoldable
            && host?.canReadFold == true
            && host?.isOperationInFlight == false
            && geometryTask == nil
            && refreshTask == nil
            && hingeDriveAngle == nil
    }

    // MARK: Lifecycle

    /// The device is ready: read the fold and follow it.
    public func start() {
        refresh()
        stateSource.start(following: self)
    }

    /// Stops following and driving; waits for the reads in flight to end.
    public func stop() async {
        stateSource.stop()
        let pendingRefresh = refreshTask
        let pendingGeometry = geometryTask
        refreshTask = nil
        geometryTask = nil
        stopCoast()
        pump?.cancel()
        hingeDriveAngle = nil
        hingeDragging = false
        pendingGeometry?.cancel()
        pendingRefresh?.cancel()
        await pendingGeometry?.value
        await pendingRefresh?.value
    }

    /// The device is gone from the client: the mirror lets go and no fold is known.
    /// `keepingPresentation` keeps the 3D scene mounted and the fold last shown: it places the
    /// cached 3D scene of a device coming back until the live reads correct it.
    public func reset(keepingPresentation: Bool = false, keepingStream: Bool = false) {
        if keepingPresentation {
            if !keepingStream { mirror.streamRestarts() }
        } else {
            mirror.deactivate()
            fold = nil
        }
    }

    /// The 3D mirror draws the device on its own model (`foldModel`); a foldable without one stays
    /// in the 2D mirror. A device known to have a model activates before its first geometry, so
    /// the mirror decodes from the stream's first synchronization point.
    public func activateMirror(showsCachedPose: Bool = true) {
        guard let foldModel else {
            if isFoldable, !reportedMissingModel {
                reportedMissingModel = true
                MirrorLog.fold.debug("Fold mirror stays 2D: no 3D model for the device device=\(self.deviceID, privacy: .id)")
            }
            return
        }
        mirror.activate(model: foldModel, deviceID: deviceID, showsCachedPose: showsCachedPose)
    }

    /// Starts from what the mirror last showed of this device, before any reading.
    public func restore(fold: MirrorDeviceFold?) {
        guard self.fold == nil else { return }
        self.fold = fold
    }

    /// The client's screen geometry changed (a read, a capture, a restore).
    public func geometryChanged(_ geometry: MirrorScreenGeometry?) {
        self.geometry = geometry
        if let held = heldOrientation, geometry?.physicalOrientation == held.rawValue { heldOrientation = nil }
        mirror.geometryChanged(geometry)
        if geometry?.isFoldable == true { activateMirror() }
    }

    // MARK: Geometry

    /// Re-reads the screen geometry for a new stream epoch. Until it lands, the mirror holds frames
    /// back (a turn can keep the frame size, so they would show turned wrong). `prepare` runs first
    /// (the client ends a pointer gesture), `apply` takes the geometry; the fold is read after.
    public func refreshGeometry(
        prepare: @escaping @MainActor () async -> Void = {},
        apply: @escaping @MainActor (MirrorScreenGeometry) -> Void
    ) {
        geometryTask?.cancel()
        mirror.awaitsGeometry = true
        geometryGeneration &+= 1
        let generation = geometryGeneration
        geometryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                // A superseded re-read leaves the newer one in charge.
                if generation == geometryGeneration {
                    geometryTask = nil
                    mirror.awaitsGeometry = false
                }
            }
            await prepare()
            do {
                let refreshed = try await service.screenInfo(deviceID: deviceID)
                try Task.checkCancellation()
                apply(refreshed)
                refresh()
            } catch is CancellationError {
                MirrorLog.fold.debug("Geometry refresh cancelled device=\(self.deviceID, privacy: .id)")
            } catch {
                MirrorLog.fold.error(
                    "Geometry refresh failed device=\(self.deviceID, privacy: .id) code=\(error: error)"
                )
            }
        }
    }

    // MARK: Poses

    /// Explicit user action only. The 3D model starts toward the pose on the click, as Device Hub
    /// does: the daemon answers only once the hinge has swept and the panel settled, and its
    /// reading then corrects it. The daemon decides how the device ends up held (the tent and the
    /// laptop turn to their own orientation; every other pose keeps it), and waits a little past a
    /// late panel.
    public func setPose(_ pose: FoldPoseName) {
        guard isFoldable, let host else { return }
        stopCoast()
        mirror.cancelTurn()
        settledDriveAngle = nil
        let previous = fold
        let service = service, deviceID = deviceID
        let started = host.runFoldOperation(
            { try await service.changeDevicePose(deviceID: deviceID, pose: pose) },
            // A failed change may have moved the hinge part way: the fold is read again.
            undo: { [weak self] in self?.refresh(duringOperation: true) },
            completion: { [weak self] fold in self?.poseChanged(fold) }
        )
        guard started else { return }
        // A pose chosen takes its own fixed half (the automatic one for it); a half chosen
        // before does not carry over, and can be chosen again after.
        mirror.fixedHalf = nil
        mirror.heldPlacement = nil
        // Where the pose comes to rest: the preset, continued to the values tuned for it
        // (`driveToTunedHinge`).
        let tuned = mirror.tuning.rotation(for: pose)
        fold = MirrorDeviceFold(
            pose: pose,
            panel: pose.presetPanel,
            hingeAngleDegrees: tuned.hingeAngle ?? previous?.hingeAngleDegrees,
            physicalOrientation: pose.ownOrientation.map { tuned.orientation ?? $0 }
                ?? previous?.physicalOrientation,
            supportedPoses: previous?.supportedPoses
        )
    }

    /// The pose change answered: its reading shows, and the pose continues to what is tuned for it.
    private func poseChanged(_ fold: MirrorDeviceFold) {
        self.fold = fold
        driveToTunedHinge(after: fold)
    }

    /// Whether the device rests in `pose`'s hinge and panel, however it is turned: a pose held
    /// on its side reads back as another pose or none.
    public func restsInShape(of pose: FoldPoseName) -> Bool {
        guard let fold else { return false }
        return Self.rests(fold, inShapeOf: pose, tuning: mirror.tuning)
    }

    private static func rests(_ fold: MirrorDeviceFold, inShapeOf pose: FoldPoseName, tuning: FoldSceneTuning) -> Bool {
        guard fold.panel == pose.presetPanel else { return false }
        if fold.pose == pose { return true }
        guard let angle = fold.hingeAngleDegrees,
              let shape = tuning.rotation(for: pose).hingeAngle
        else { return false }
        return abs(angle - shape) <= driveReadingOffDegrees
    }

    /// A pose reached through the daemon's preset continues to the angle and orientation tuned
    /// for it, where they differ from the readings.
    private func driveToTunedHinge(after fold: MirrorDeviceFold) {
        guard let pose = fold.pose else { return }
        let tuned = mirror.tuning.rotation(for: pose)
        // Only a pose with its own orientation is turned: every other one stays held as it is.
        if pose.ownOrientation != nil,
           let orientation = tuned.orientation.flatMap(DevicePhysicalOrientation.init(rawValue:)),
           orientation.rawValue != fold.physicalOrientation
        {
            driveOrientation(to: orientation)
        }
        if let angle = tuned.hingeAngle,
           let reading = fold.hingeAngleDegrees,
           abs(angle - reading) > 0.5
        {
            driveHinge(to: angle)
            endHingeDrive()
        }
    }

    // MARK: Hinge

    /// Moves the real hinge continuously (the slider); the 3D model follows at once and the
    /// guest lights panels by its own hysteresis. Values coalesce: the latest wins.
    public func driveHinge(to degrees: Double) {
        stopCoast()
        applyHingeDrive(degrees)
    }

    private func applyHingeDrive(_ degrees: Double) {
        guard isFoldable, host?.acceptsFoldInput == true, let pump else { return }
        let clamped = min(max(degrees, 0), 180)
        hingeDriveAngle = clamped
        hingeDragging = true
        mirror.hingeDriven(clamped)
        pump.hinge(clamped)
    }

    /// Ends a slider drag: once the last value is applied, the fold is read back.
    public func endHingeDrive() {
        guard hingeDriveAngle != nil else { return }
        hingeDragging = false
        if pump?.isActive != true { driveSettled() }
    }

    /// The 3D mirror's edge grip is grabbed. False when the model is not shown.
    public func beginEdgeDrag() -> Bool {
        guard isFoldable, host?.acceptsFoldInput == true, pump != nil else { return false }
        stopCoast()
        mirror.cancelTurn()
        hingeFling = HingeFling()
        return mirror.beginEdgeDrag()
    }

    /// The grip moved `translation` from where it was grabbed: the hinge takes the angle that
    /// puts the free edge under the pointer, through the slider's path.
    public func edgeDragged(by translation: CGSize) {
        guard let angle = mirror.hingeAngle(forEdgeDraggedBy: translation) else { return }
        dragHinge(to: angle, at: uptime())
    }

    /// The hinge carried by the hand to `angle` at `time` (uptime seconds): driven, and counted
    /// toward the release speed.
    func dragHinge(to angle: Double, at time: Double) {
        driveHinge(to: angle)
        hingeFling.record(angle, at: time)
    }

    /// Let go, the hinge coasts on the release speed: near either end, or flicked toward one, it
    /// settles shut or flat (`HingeFling`); between, it stays where it was let go.
    public func endEdgeDrag() {
        mirror.endEdgeDrag()
        if let angle = hingeDriveAngle {
            let now = uptime()
            let settled = hingeFling.settle(from: angle, at: now)
            MirrorLog.fold.debug(
                "Fold grip drag ended hinge=\(angle, privacy: .public) velocity=\(self.hingeFling.velocity(at: now), privacy: .public) settles=\(settled ?? -1, privacy: .public)"
            )
            if let settled, settled != angle {
                coast(HingeCoast(from: angle, to: settled, velocity: hingeFling.velocity(at: now)))
                return
            }
        }
        endHingeDrive()
    }

    /// Whether the hinge is coasting to where a grip release sends it.
    public var isCoasting: Bool { coastTask != nil }

    /// Carries the hinge to the end it settles at, a step per frame through the slider's path,
    /// then ends the drive as the slider does.
    private func coast(_ coast: HingeCoast) {
        coastTask?.cancel()
        let step = timing.coastStep
        coastTask = Task { [weak self] in
            let start = ContinuousClock.now
            while !Task.isCancelled {
                guard let self else { return }
                let elapsed = (ContinuousClock.now - start) / .seconds(1)
                applyHingeDrive(coast.angle(at: elapsed))
                if coast.isFinished(at: elapsed) {
                    coastTask = nil
                    endHingeDrive()
                    return
                }
                do {
                    try await Task.sleep(for: step)
                } catch {
                    MirrorLog.fold.debug("Hinge coast stopped where it was")
                    return
                }
            }
        }
    }

    /// A new hand on the hinge (grip, slider, pose) stops a coast where it is.
    private func stopCoast() {
        coastTask?.cancel()
        coastTask = nil
    }

    /// The drive went idle: the slider and the model stay where the drag left them; the read-back
    /// only corrects what the guest did differently (another panel, or an angle off by more than
    /// noise).
    private func driveSettled() {
        guard !hingeDragging else { return }
        if let angle = hingeDriveAngle {
            settledDriveAngle = angle
            settledDriveAt = .now
            fold = fold.map {
                MirrorDeviceFold(
                    pose: nil,
                    panel: $0.panel,
                    hingeAngleDegrees: angle,
                    physicalOrientation: $0.physicalOrientation,
                    supportedPoses: $0.supportedPoses
                )
            }
        }
        hingeDriveAngle = nil
        refresh()
    }

    // MARK: Turning

    /// The rotate buttons' order, counterclockwise (landscape-left = top turned left).
    public static let turnOrder: [DevicePhysicalOrientation] = [
        .portrait, .landscapeLeft, .portraitUpsideDown, .landscapeRight,
    ]

    /// A drag on the 3D mirror's background (or a rotate gesture) turns the model freely.
    /// False when the model is not shown.
    public func beginTurn(_ input: FoldMirrorController.TurnInput) -> Bool {
        guard isFoldable, host?.acceptsFoldInput == true else { return false }
        return mirror.beginTurn(input)
    }

    public func turned(pan: CGSize? = nil, roll: Double? = nil) {
        mirror.turned(pan: pan, roll: roll)
    }

    /// Let go, the device is held in the nearest official placement: the placement, the fixed
    /// half and the orientation (the guest turns with it); the hinge stays where it is.
    /// Returns whether the model snapped (both inputs were let go), for the client's haptic.
    @discardableResult
    public func endTurn(_ input: FoldMirrorController.TurnInput) -> Bool {
        guard let snap = mirror.endTurn(input) else { return false }
        mirror.heldPlacement = snap.placement
        mirror.fixedHalf = snap.fixedHalf
        if snap.orientation != fold?.physicalOrientation,
           let orientation = DevicePhysicalOrientation(rawValue: snap.orientation)
        {
            driveOrientation(to: orientation)
        }
        mirror.settleTurn()
        return true
    }

    /// Turns the device a quarter turn (clockwise or counterclockwise on screen). The tent is
    /// shown from behind, where the device turning one way reads as the other: there it turns
    /// the other way, so the picture turns as asked.
    public func rotateDevice(clockwise asked: Bool) {
        let clockwise = mirror.placementPose == .tent ? !asked : asked
        let order = Self.turnOrder
        let current: DevicePhysicalOrientation
        if let turns = host?.shownDeviceTurns {
            // Display rotation counts clockwise. The order below counts counterclockwise.
            current = order[(order.count - turns % order.count) % order.count]
        } else {
            current = (fold?.physicalOrientation ?? heldOrientation?.rawValue ?? geometry?.physicalOrientation)
                .flatMap(DevicePhysicalOrientation.init(rawValue:)) ?? .portrait
        }
        let index = order.firstIndex(of: current) ?? 0
        // The order runs counterclockwise (landscape-left = top turned left).
        driveOrientation(to: order[(index + (clockwise ? order.count - 1 : 1)) % order.count])
    }

    /// Holds the device in `orientation` at once; the guest redraws for it and the 3D model turns
    /// with it, so the screen is never shown against the way the guest draws it.
    public func driveOrientation(to orientation: DevicePhysicalOrientation) {
        let canRotate = host?.canRotate == true, ready = host?.acceptsFoldInput == true
        guard canRotate, ready, let pump else {
            MirrorLog.fold.debug(
                "Device turn skipped orientation=\(orientation.rawValue, privacy: .private) canRotate=\(canRotate, privacy: .public) ready=\(ready, privacy: .public)"
            )
            return
        }
        MirrorLog.fold.debug("Device turn sent orientation=\(orientation.rawValue, privacy: .private)")
        if host?.showsTurnItself(to: orientation) == true {
            pump.orientation(orientation)
            return
        }
        // The stream reports the turn as a new geometry, read back like any other.
        heldOrientation = orientation
        // The fold forwards to the 3D mirror, which turns the model at once.
        fold = fold.map {
            MirrorDeviceFold(
                pose: nil,
                panel: $0.panel,
                hingeAngleDegrees: $0.hingeAngleDegrees,
                physicalOrientation: orientation.rawValue,
                supportedPoses: $0.supportedPoses
            )
        }
        pump.orientation(orientation)
    }

    private func turnRefused(to orientation: DevicePhysicalOrientation, error: any Error) {
        // An earlier queued turn must not undo a later turn the mirror already shows.
        guard pump?.hasQueuedOrientation != true else { return }
        if heldOrientation == orientation {
            heldOrientation = nil
            let reported = geometry?.physicalOrientation
            fold = fold.map {
                MirrorDeviceFold(
                    pose: nil,
                    panel: $0.panel,
                    hingeAngleDegrees: $0.hingeAngleDegrees,
                    physicalOrientation: reported ?? $0.physicalOrientation,
                    supportedPoses: $0.supportedPoses
                )
            }
        } else if host?.shownDeviceTurns == nil {
            return
        }
        host?.turnRefused(to: orientation, error: error)
    }

    // MARK: Reading

    /// Re-reads the fold: the lit panel can change outside the client.
    public func refresh() {
        refresh(duringOperation: false)
    }

    /// A pose change in flight publishes its own result, so a read never races it; only that
    /// change, when it fails, reads during itself (`duringOperation`).
    private func refresh(duringOperation: Bool) {
        guard isFoldable else {
            fold = nil
            return
        }
        guard duringOperation || host?.isOperationInFlight != true else { return }
        refreshTask?.cancel()
        // A task that was not cancelled is still `refreshTask`: only a newer read or `stop()`
        // replaces it, and both cancel it first. So every way out clears it, or the watch, which
        // reads only while no read is in flight, would never read again.
        refreshTask = Task { [weak self, service, deviceID] in
            let reading: MirrorDeviceFold
            do {
                reading = try await service.deviceFold(deviceID: deviceID)
            } catch {
                guard let self, !Task.isCancelled else {
                    MirrorLog.fold.debug("Fold refresh cancelled device=\(deviceID, privacy: .id)")
                    return
                }
                // Non-blocking: the poses stay usable, without a checkmark.
                MirrorLog.fold.debug(
                    "Fold refresh failed device=\(deviceID, privacy: .id) code=\(error: error)"
                )
                refreshFailed()
                return
            }
            guard let self, !Task.isCancelled else {
                MirrorLog.fold.debug("Fold refresh cancelled device=\(deviceID, privacy: .id)")
                return
            }
            refreshTask = nil
            guard duringOperation || host?.isOperationInFlight != true else { return }
            fold = keepingDrivenAngle(reading)
            failedRefreshes = 0
        }
    }

    /// A failed read clears the fold and retries with backoff, while the fold is still unknown and
    /// the mirror shown.
    private func refreshFailed() {
        fold = nil
        failedRefreshes += 1
        let delay = min(30, 1 << min(failedRefreshes - 1, 5))
        refreshTask = Task { [weak self, deviceID] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                MirrorLog.fold.debug("Fold read retry cancelled device=\(deviceID, privacy: .id)")
                return
            }
            guard let self, !Task.isCancelled else { return }
            refreshTask = nil
            guard isFoldable, isActive, fold == nil else { return }
            refresh()
        }
    }

    /// The fold observation of this driver's device, for the source that follows it.
    func foldObservations() -> AsyncThrowingStream<MirrorFoldObservation, any Error> {
        service.observeDeviceFold(deviceID: deviceID)
    }

    /// A pushed reading, under the same gates as a read of the driver's own: an operation, a
    /// geometry re-read, a read or a hinge drive in flight publish their own result.
    func observed(_ observation: MirrorFoldObservation) {
        guard acceptsFoldReading else { return }
        switch observation {
        case let .available(reading):
            fold = keepingDrivenAngle(reading)
        case let .unavailable(error):
            // Non-blocking: the poses stay usable, without a checkmark.
            MirrorLog.fold.debug("Fold unavailable device=\(self.deviceID, privacy: .id) code=\(error: error)")
            fold = nil
        case let .stale(error):
            MirrorLog.fold.debug("Fold watch stale device=\(self.deviceID, privacy: .id) code=\(error: error)")
        }
    }

    /// The guest's hinge sensor neither reports the commanded angle nor reports it at once
    /// (measured, Xcode 27.2: the reading still shows the previous angle ~2.5 s after a drive;
    /// then 170° reads 161.5°, 140° reads 132.9°, 175°–179° read 180° and 2°–6° read 0°, naming
    /// the open and closed poses). So after a drive the model and the slider keep the angle the
    /// hand left; a reading is followed only past the sensor's lag and when it is far from that
    /// angle (the CLI or Device Hub turned the hinge).
    private func keepingDrivenAngle(_ reading: MirrorDeviceFold) -> MirrorDeviceFold {
        guard let driven = settledDriveAngle,
              let kept = Self.drivenFold(
                  reading: reading,
                  driven: driven,
                  sinceDrive: settledDriveAt.map { $0.duration(to: .now) } ?? timing.driveReadingLag,
                  lag: timing.driveReadingLag
              )
        else {
            settledDriveAngle = nil
            return reading
        }
        return kept
    }

    /// The fold to show for `reading` after a drive left the hinge at `driven`, or nil once the
    /// reading is to be followed.
    public static func drivenFold(
        reading: MirrorDeviceFold,
        driven: Double,
        sinceDrive: Duration,
        lag: Duration = Timing().driveReadingLag
    ) -> MirrorDeviceFold? {
        guard let measured = reading.hingeAngleDegrees else { return nil }
        if sinceDrive >= lag, abs(measured - driven) > driveReadingOffDegrees { return nil }
        return MirrorDeviceFold(
            pose: nil,
            panel: reading.panel,
            hingeAngleDegrees: driven,
            physicalOrientation: reading.physicalOrientation,
            supportedPoses: reading.supportedPoses
        )
    }
}
