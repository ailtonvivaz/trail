import Foundation
import TrailAndroidEmulatorControl
import TrailAndroidShared
import TrailRuntime

/// One read of the guest's fold-relevant state: the panels and the lit one (`dumpsys display`)
/// and the committed device state (`cmd device_state state`).
struct AndroidFoldGuestReading: Sendable, Hashable {
    let snapshot: AndroidDisplaySnapshot
    let committedState: AndroidCommittedDeviceState?
}

/// Reads the guest's fold state. Injectable so the fold orchestration is testable without a guest.
protocol AndroidFoldGuestReader: Sendable {
    func read() async throws -> AndroidFoldGuestReading
}

/// Both guest reads in one ADB shell round trip.
struct AndroidADBFoldGuestReader: AndroidFoldGuestReader {
    static let separator = "__TRAIL_FOLD_DUMPSYS_DISPLAY__"
    static let shellScript = "cmd device_state state; echo \(separator); dumpsys display"

    let adbPath: String
    let serial: String
    let commandExecutor: any AndroidCommandExecuting
    let timeoutNanoseconds: UInt64

    func read() async throws -> AndroidFoldGuestReading {
        let result = try await commandExecutor.run(
            AndroidCommand(
                executable: adbPath,
                arguments: ["-s", serial, "shell", Self.shellScript],
                outputLimitBytes: 4 * 1_024 * 1_024
            ),
            timeoutNanoseconds: timeoutNanoseconds
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator did not answer the fold state read over ADB.",
                retryable: true,
                details: [
                    .init(key: "operation", value: "android-fold-guest-read"),
                    .init(key: "termination", value: String(describing: result.termination)),
                ]
            )
        }
        return Self.reading(from: result.standardOutput)
    }

    static func reading(from output: String) -> AndroidFoldGuestReading {
        let parts = output.components(separatedBy: separator)
        let stateOutput = parts.count > 1 ? parts[0] : ""
        let displayOutput = parts.count > 1 ? parts[1] : output
        return AndroidFoldGuestReading(
            snapshot: AndroidDisplaySnapshot.parse(dumpsysDisplay: displayOutput),
            committedState: AndroidCommittedDeviceState.parse(stateOutput)
        )
    }
}

/// Finds whether a Session's device is a real two-panel foldable: one guest read at Session setup.
enum AndroidFoldLayoutProbe {
    static func probe(_ guest: any AndroidFoldGuestReader, serial: String) async -> AndroidFoldPanelLayout? {
        do {
            let reading = try await guest.read()
            let layout = AndroidFoldPanelLayout(snapshot: reading.snapshot)
            AndroidHostFoldController.debugLog(
                "android_fold_layout_probed",
                [
                    "serial": serial,
                    "builtInPanels": String(reading.snapshot.builtInPanels.count),
                    "foldable": String(layout != nil),
                ]
            )
            return layout
        } catch {
            // Best effort: the Session works without the fold; fold calls then say why.
            AndroidHostFoldController.debugLog(
                "android_fold_layout_probe_failed",
                ["serial": serial, "causeType": String(reflecting: type(of: error))]
            )
            return nil
        }
    }
}

/// Whether the guest's lit panel agrees with the Emulator's hinge. A guest told to take another
/// device state (`cmd device_state state N`, an app asking for rear display mode) lights a panel
/// the hinge does not explain; the Emulator's own capture (gRPC, console) then composes the panel
/// at the wrong size, so it is not trusted.
enum AndroidFoldConsistency: Sendable, Hashable {
    case consistent
    case diverged(AndroidFoldDivergence)
}

struct AndroidFoldDivergence: Sendable, Hashable {
    let hingeAngleDegrees: Double
    let expectedPanel: AndroidFoldPanel
    let litPanel: AndroidFoldPanel
    let committedState: AndroidCommittedDeviceState?

    var details: [TrailErrorDetail] {
        [
            .init(key: "reason", value: "guest_device_state_diverged"),
            .init(key: "hingeAngleDegrees", value: String(hingeAngleDegrees)),
            .init(key: "expectedPanel", value: expectedPanel.rawValue),
            .init(key: "litPanel", value: litPanel.rawValue),
            .init(key: "committedState", value: committedState?.name ?? "unknown"),
        ]
    }
}

/// The host authority for an Android foldable Emulator (Pixel Fold family) in one Session
/// generation: the fold itself through the Emulator's physical model (one persistent gRPC
/// connection, opened on first use and closed with the Session), and the lit panel from the guest.
///
/// The Emulator's model is exact and immediate (the hinge and rotation read back as set); the
/// guest decides which panel is lit, with hysteresis. A change sweeps the hinge host-side
/// (ease-out, 60 Hz), holds the pose's orientation through the model rotation, and waits, bounded,
/// for the guest to light the expected panel. Same contract as the iOS host fold controller.
actor AndroidHostFoldController {
    struct Timing: Sendable {
        /// After the hinge reached its target, the guest must light the expected panel this soon.
        var panelSettleTimeoutNanoseconds: UInt64 = 8_000_000_000
        /// Guest reads cost an ADB round trip; poll at this pace.
        var pollNanoseconds: UInt64 = 150_000_000
        /// The Emulator takes a value per frame of a 60 Hz sweep.
        var sweepFrameNanoseconds: UInt64 = 16_666_667
        /// The model reads back as set; anything farther moved under us.
        var hingeReachToleranceDegrees = 0.5
        /// A lit panel the hinge does not explain must persist this long to be a divergence, not
        /// the guest still switching.
        var divergenceConfirmSeconds: TimeInterval = 1.5
    }

    typealias ControlFactory = @Sendable () throws -> any AndroidEmulatorFoldControlling

    private let layout: AndroidFoldPanelLayout
    private let ranges: AndroidFoldHingeRanges
    private let guest: any AndroidFoldGuestReader
    private let makeControl: ControlFactory
    private let timing: Timing
    private let now: @Sendable () -> TimeInterval
    private let serial: String

    private var control: (any AndroidEmulatorFoldControlling)?
    /// A factory failure is permanent for the generation (no token: not started by Trail).
    private var controlFailure: TrailError?
    private var isClosed = false

    /// Bumped by every change this Session makes; a cached display older than it is re-read.
    private var epoch: UInt64 = 0
    private var cachedDisplay: (epoch: UInt64, pixelSize: ScreenPixelSize, display: ScreenDisplay)?
    private(set) var consistency: AndroidFoldConsistency = .consistent
    /// When the current mismatch between hinge and lit panel was first seen.
    private var mismatchSince: TimeInterval?
    /// Open `changes()` streams, told about every change this Session makes.
    private var changeSubscribers = DeviceFoldChangeSubscribers()

    init(
        layout: AndroidFoldPanelLayout,
        serial: String,
        guest: any AndroidFoldGuestReader,
        control: @escaping ControlFactory,
        ranges: AndroidFoldHingeRanges = .init(),
        timing: Timing = .init(),
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.layout = layout
        self.serial = serial
        self.guest = guest
        makeControl = control
        self.ranges = ranges
        self.timing = timing
        self.now = now
    }

    /// The Emulator's own capture can be trusted for the lit panel.
    var isHostCaptureTrusted: Bool {
        if case .diverged = consistency { return false }
        return true
    }

    // MARK: Fold

    func state() async throws -> DeviceFoldState {
        let control = try requireControl()
        let angle = try await control.hingeAngle()
        let orientation = try await physicalOrientation(control)
        var reading = try await guest.read()
        var panel = try litPanel(reading)
        // A mismatch right after a change elsewhere is the guest still switching: look again
        // until it agrees or the mismatch has lasted long enough to be a divergence.
        while evaluate(angle: angle, panel: panel, reading: reading), !isDiverged {
            try await Task.sleep(nanoseconds: timing.pollNanoseconds)
            reading = try await guest.read()
            panel = try litPanel(reading)
        }
        return try foldState(panel: panel, angle: angle, orientation: orientation)
    }

    func change(_ request: DeviceFoldChangeRequest) async throws -> DeviceFoldState {
        let control = try requireControl()
        if case let .pose(pose) = request.target, !ranges.reaches(pose) {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Android foldable cannot hold the \(pose.rawValue) pose: it lights the "
                    + "inner panel from about 35° to 180°, so no half-open pose shows the cover.",
                details: [
                    .init(key: "capability", value: "fold"),
                    .init(key: "pose", value: pose.rawValue),
                    .init(key: "reason", value: "pose_unreachable"),
                ]
            )
        }
        // Moving the hinge cannot move a guest held in another device state: say so instead of
        // timing out on a panel that will never light.
        let startAngle = try await control.hingeAngle()
        let before = try await guest.read()
        if evaluate(angle: startAngle, panel: try litPanel(before), reading: before), isDiverged,
           case let .diverged(divergence) = consistency
        {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android guest lights a panel its hinge does not explain (a device state "
                    + "set inside the guest). Reset it (`adb shell cmd device_state state reset`) to fold.",
                details: divergence.details
            )
        }
        epoch &+= 1
        defer {
            epoch &+= 1
            // The hinge may have moved even when the change fails: observers read it again.
            changeSubscribers.signal()
        }
        let target = request.target.angleDegrees
        try await sweepHinge(control, from: startAngle, to: target, sweepMilliseconds: request.sweepMilliseconds)
        let reached = try await control.hingeAngle()
        guard abs(reached - target) <= timing.hingeReachToleranceDegrees else {
            throw TrailError(
                code: .timeout,
                message: "The foldable's hinge did not reach the requested angle in time.",
                retryable: true,
                details: [
                    .init(key: "targetDegrees", value: String(target)),
                    .init(key: "readingDegrees", value: String(reached)),
                ]
            )
        }
        let expected = request.target.expectedPosture.map(AndroidFoldPanel.init)
            ?? ranges.expectedPanel(atDegrees: target)
        let panel = try await waitForPanel(expected)
        if let orientation = request.orientation {
            try await setRotation(control, orientation)
        }
        let held = try await physicalOrientation(control)
        return try foldState(panel: panel, angle: reached, orientation: held)
    }

    /// Applies a continuous drive at once, without waiting for the guest to light a panel.
    func drive(_ drive: DeviceFoldDrive) async throws {
        let control = try requireControl()
        switch drive {
        case let .hinge(degrees):
            try await control.setHingeAngle(degrees)
        }
        epoch &+= 1
        changeSubscribers.signal()
    }

    /// Turns the device through the model rotation (the same one a pose holds), so the
    /// accelerometer and the orientation read back agree.
    func setOrientation(_ orientation: DevicePhysicalOrientation) async throws {
        let control = try requireControl()
        try await setRotation(control, try orientation.validatedHeld())
        epoch &+= 1
        changeSubscribers.signal()
    }

    /// The Emulator's model can be driven (a Trail-started Emulator, token present). Without it the
    /// device still turns through the console accelerometer; only the fold needs the model.
    var canDriveModel: Bool { optionalControl() != nil }

    // MARK: Change signal

    /// "The fold may have changed", for observers that re-read `state()` on a signal: every
    /// posture change the Emulator's model notifies (gRPC `streamNotification`, changes made
    /// outside Trail included) and every change this Session makes. The Emulator notifies the
    /// posture, not the hinge angle or the rotation, so a hinge moved outside Trail within one
    /// posture range, or a rotation from the Emulator's window, is only seen by the observer's
    /// safety read. The guest's lit panel lags the hinge; `state()` already waits for it. Ends
    /// with `close()`. Fails like the fold when the model cannot be driven.
    func changes() throws -> AsyncStream<Void> {
        let control = try requireControl()
        let subscriber = changeSubscribers.add()
        let continuation = subscriber.continuation
        let postures = control.postureChanges()
        let serial = serial
        let relay = Task {
            var isFirst = true
            do {
                for try await _ in postures {
                    // The current posture arrives first, on subscription: not a change.
                    if isFirst {
                        isFirst = false
                        continue
                    }
                    continuation.yield()
                }
                guard !Task.isCancelled else { return }
                Self.debugLog("android_fold_posture_stream_ended", ["serial": serial])
            } catch {
                guard !Task.isCancelled else { return }
                // The Session's own changes still signal; the rest waits for the safety read.
                Self.debugLog(
                    "android_fold_posture_stream_failed",
                    ["serial": serial, "causeType": String(reflecting: type(of: error))]
                )
            }
        }
        let id = subscriber.id
        continuation.onTermination = { [weak self] _ in
            relay.cancel()
            Task { await self?.removeChangeSubscriber(id) }
        }
        return subscriber.stream
    }

    private func removeChangeSubscriber(_ id: UInt64) {
        changeSubscribers.remove(id)
    }

    // MARK: Geometry

    /// Adds the lit panel's display and the model's physical orientation to a geometry measured on
    /// logical display 0. The display is cached per upright size: a fold or a quarter turn changes
    /// the size; a change this Session makes invalidates it. A miss costs one guest read.
    func decorate(_ geometry: ScreenGeometry) async throws -> ScreenGeometry {
        guard !isClosed else {
            throw TrailError(code: .runnerUnavailable, message: "The Android Emulator Session is shutting down.")
        }
        guard let pixelSize = geometry.pixelSize else { return geometry }
        let orientation = await hostOrientation() ?? geometry.devicePhysicalOrientation
        if let cachedDisplay, cachedDisplay.epoch == epoch, cachedDisplay.pixelSize == pixelSize {
            do {
                return try Self.geometry(geometry, display: cachedDisplay.display, orientation: orientation)
            } catch {
                // Same size, other shape (a panel swap to an equal size): read the guest again.
                Self.debugLog(
                    "android_fold_cached_display_rejected",
                    ["serial": serial, "cause": String(describing: error)]
                )
            }
        }
        var lastError: (any Error)?
        for attempt in 0 ..< 2 {
            let reading = try await guest.read()
            let panel = try litPanel(reading)
            guard let rotation = reading.snapshot.defaultDisplay?.rotation else {
                lastError = Self.litPanelUnresolved(reading, reason: "default_display_rotation_missing")
                continue
            }
            let display = try layout.display(for: panel, rotation: rotation)
            if let angle = await hostHingeAngle() {
                _ = evaluate(angle: angle, panel: panel, reading: reading)
            }
            do {
                let decorated = try Self.geometry(geometry, display: display, orientation: orientation)
                cachedDisplay = (epoch, pixelSize, display)
                return decorated
            } catch {
                // The guest swapped panels or turned between the geometry read and this one.
                Self.debugLog(
                    "android_fold_display_mismatch",
                    [
                        "serial": serial,
                        "attempt": String(attempt),
                        "pixelSize": "\(pixelSize.width)x\(pixelSize.height)",
                        "panel": panel.rawValue,
                        "rotation": String(rotation),
                    ]
                )
                lastError = error
            }
        }
        throw TrailError(
            code: .deviceNotReady,
            message: "The Android foldable's lit panel is changing; read the screen again.",
            retryable: true,
            details: [
                .init(key: "capability", value: "fold"),
                .init(key: "reason", value: "lit_panel_changing"),
                .init(key: "cause", value: lastError.map { String(describing: $0) } ?? "unknown"),
            ]
        )
    }

    /// Stops using the Emulator model. The connection belongs to the Session, which closes it.
    func close() async {
        guard !isClosed else { return }
        isClosed = true
        control = nil
        changeSubscribers.finishAll()
    }

    // MARK: Internals

    private var isDiverged: Bool {
        if case .diverged = consistency { return true }
        return false
    }

    private func requireControl() throws -> any AndroidEmulatorFoldControlling {
        guard !isClosed else {
            throw TrailError(code: .runnerUnavailable, message: "The Android Emulator Session is shutting down.")
        }
        if let control { return control }
        if let controlFailure { throw controlFailure }
        do {
            let made = try makeControl()
            control = made
            return made
        } catch let error as TrailError {
            controlFailure = error
            throw error
        } catch {
            let mapped = TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator fold control could not be opened.",
                retryable: true,
                details: [.init(key: "causeType", value: String(reflecting: type(of: error)))]
            )
            throw mapped
        }
    }

    /// The control when it can be had, else nil (debug-logged once per cause): geometry works
    /// without the model, only the fold needs it.
    private func optionalControl() -> (any AndroidEmulatorFoldControlling)? {
        let hadFailure = controlFailure != nil
        do {
            return try requireControl()
        } catch {
            if !hadFailure {
                Self.debugLog(
                    "android_fold_control_unavailable",
                    ["serial": serial, "cause": String(describing: error)]
                )
            }
            return nil
        }
    }

    private func hostOrientation() async -> DevicePhysicalOrientation? {
        guard let control = optionalControl() else { return nil }
        do {
            return try await physicalOrientation(control)
        } catch {
            Self.debugLog(
                "android_fold_rotation_read_failed",
                ["serial": serial, "causeType": String(reflecting: type(of: error))]
            )
            return nil
        }
    }

    private func hostHingeAngle() async -> Double? {
        guard let control = optionalControl() else { return nil }
        do {
            return try await control.hingeAngle()
        } catch {
            Self.debugLog(
                "android_fold_hinge_read_failed",
                ["serial": serial, "causeType": String(reflecting: type(of: error))]
            )
            return nil
        }
    }

    private func physicalOrientation(_ control: any AndroidEmulatorFoldControlling) async throws -> DevicePhysicalOrientation? {
        let rotation = try await control.rotation()
        return DevicePhysicalOrientation.androidEmulator(rotationX: rotation.x, y: rotation.y, z: rotation.z)
    }

    private func setRotation(
        _ control: any AndroidEmulatorFoldControlling,
        _ orientation: DevicePhysicalOrientation
    ) async throws {
        guard let z = orientation.androidEmulatorZDegrees else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Android Emulator rotation cannot hold this orientation.",
                details: [.init(key: "orientation", value: orientation.rawValue)]
            )
        }
        try await control.setRotation(AndroidEmulatorRotation(x: 0, y: 0, z: z))
    }

    /// Ease-out at 60 Hz, paced by elapsed time; the last value is the exact target.
    private func sweepHinge(
        _ control: any AndroidEmulatorFoldControlling,
        from start: Double,
        to target: Double,
        sweepMilliseconds: UInt64
    ) async throws {
        let duration = Double(sweepMilliseconds) / 1_000
        if duration > 0, abs(target - start) > timing.hingeReachToleranceDegrees {
            let began = now()
            while true {
                let progress = min(1, (now() - began) / duration)
                if progress >= 1 { break }
                let eased = 1 - pow(1 - progress, 3)
                try await control.setHingeAngle(start + (target - start) * eased)
                try await Task.sleep(nanoseconds: timing.sweepFrameNanoseconds)
            }
        }
        try await control.setHingeAngle(target)
    }

    /// Waits until the guest lights `expected` (any panel when nil, inside the hysteresis band).
    private func waitForPanel(_ expected: AndroidFoldPanel?) async throws -> AndroidFoldPanel {
        let deadline = now() + Double(timing.panelSettleTimeoutNanoseconds) / 1_000_000_000
        var reading = try await guest.read()
        while true {
            let panel = try? litPanel(reading)
            if let panel, expected == nil || panel == expected {
                consistency = .consistent
                mismatchSince = nil
                return panel
            }
            guard now() < deadline else {
                var details: [TrailErrorDetail] = [
                    .init(key: "litPanel", value: panel?.rawValue ?? "unresolved"),
                    .init(key: "committedState", value: reading.committedState?.name ?? "unknown"),
                ]
                if let expected { details.append(.init(key: "expectedPanel", value: expected.rawValue)) }
                throw TrailError(
                    code: .timeout,
                    message: "The foldable did not light the expected panel in time.",
                    retryable: true,
                    details: details
                )
            }
            try await Task.sleep(nanoseconds: timing.pollNanoseconds)
            reading = try await guest.read()
        }
    }

    /// Records whether the lit panel agrees with the hinge; returns true while they disagree.
    /// A disagreement that lasts `divergenceConfirmSeconds` becomes a divergence (debug-logged).
    @discardableResult
    private func evaluate(angle: Double, panel: AndroidFoldPanel, reading: AndroidFoldGuestReading) -> Bool {
        guard let expected = ranges.expectedPanel(atDegrees: angle), expected != panel else {
            if case let .diverged(previous) = consistency {
                Self.debugLog(
                    "android_fold_divergence_cleared",
                    ["serial": serial, "litPanel": panel.rawValue, "previous": previous.litPanel.rawValue]
                )
            }
            consistency = .consistent
            mismatchSince = nil
            return false
        }
        let at = now()
        let since = mismatchSince ?? at
        mismatchSince = since
        guard at - since >= timing.divergenceConfirmSeconds else { return true }
        let divergence = AndroidFoldDivergence(
            hingeAngleDegrees: angle,
            expectedPanel: expected,
            litPanel: panel,
            committedState: reading.committedState
        )
        if consistency != .diverged(divergence) {
            Self.debugLog(
                "android_fold_divergence",
                Dictionary(uniqueKeysWithValues: divergence.details.map { ($0.key, $0.value) })
                    .merging(["serial": serial]) { current, _ in current }
            )
        }
        consistency = .diverged(divergence)
        return true
    }

    private func litPanel(_ reading: AndroidFoldGuestReading) throws -> AndroidFoldPanel {
        guard let defaultDisplay = reading.snapshot.defaultDisplay else {
            throw Self.litPanelUnresolved(reading, reason: "default_display_unresolved")
        }
        guard let panel = layout.panel(physicalID: defaultDisplay.physicalID) else {
            throw Self.litPanelUnresolved(reading, reason: "default_display_not_built_in")
        }
        return panel
    }

    private func foldState(
        panel: AndroidFoldPanel,
        angle: Double,
        orientation: DevicePhysicalOrientation?
    ) throws -> DeviceFoldState {
        try DeviceFoldState(
            posture: panel.posture,
            hingeAngleDegrees: angle,
            displayIdentifier: layout.builtIn(panel).port,
            panelCount: layout.panelCount,
            orientation: orientation,
            // The poses `change` accepts: the hinge ranges decide which panel each one lights.
            supportedPoses: DevicePose.allCases.filter(ranges.reaches)
        )
    }

    private static func geometry(
        _ geometry: ScreenGeometry,
        display: ScreenDisplay,
        orientation: DevicePhysicalOrientation?
    ) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: geometry.viewportInScreenPoints,
            pixelSize: geometry.pixelSize,
            scale: geometry.scale,
            devicePhysicalOrientation: orientation,
            display: display,
            cornerRadii: geometry.cornerRadii
        )
    }

    private static func litPanelUnresolved(_ reading: AndroidFoldGuestReading, reason: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "The Android foldable's lit panel could not be resolved from the guest.",
            details: [
                .init(key: "capability", value: "fold"),
                .init(key: "reason", value: reason),
                .init(
                    key: "defaultDisplay",
                    value: reading.snapshot.defaultDisplay.map { String($0.physicalID) } ?? "none"
                ),
                .init(key: "builtInPanels", value: String(reading.snapshot.builtInPanels.count)),
            ]
        )
    }

    static func debugLog(_ event: StaticString, _ context: [String: String]) {
        let fields = context.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        AndroidLog.fold.debug("\(event, privacy: .public) \(fields, privacy: .private)")
    }
}
