import Foundation
import TrailRuntime

/// The CoreDevice surface a foldable Session drives from the host: hinge and display readings,
/// and the virtual-machine controls Device Hub's hinge slider and orientation picker send.
/// Injectable so the fold orchestration is testable without a guest.
protocol IOSFoldHardware: Sendable {
    func motionCapabilities() async throws -> IOSCoreDeviceMotionCapabilities
    /// The current report first, then one per display change.
    func displayReports() -> AsyncThrowingStream<IOSCoreDeviceDisplayReport, any Error>
    /// The last known angle first, then every change.
    func hingeAngles() -> AsyncThrowingStream<IOSHingeAngleSample, any Error>
    /// The physical orientation, current first, then every change.
    func deviceMotionStates() -> AsyncThrowingStream<IOSDeviceMotionStateSample, any Error>
    /// Returns once the guest dispatched the report; its effect is read back, not assumed.
    func apply(_ control: IOSVirtualMachineControl) async throws
    /// The device type's display list: each integrated panel's native shape.
    var screenMap: IOSCoreDeviceScreenMap? { get }
    func close()
}

/// Live hardware of one booted simulator: a CoreDevice client for readings and a kept
/// `dtuhidd` vendor-defined connection for the controls.
final class IOSCoreDeviceFoldHardware: IOSFoldHardware {
    private let client: IOSCoreDeviceClient
    private let writer: IOSVirtualMachineControlWriter

    init(client: IOSCoreDeviceClient) {
        self.client = client
        writer = client.virtualMachineControlWriter()
    }

    static func live(udid: String) throws -> IOSCoreDeviceFoldHardware {
        IOSCoreDeviceFoldHardware(client: try IOSCoreDeviceClient.live(udid: udid))
    }

    func motionCapabilities() async throws -> IOSCoreDeviceMotionCapabilities {
        try await client.motionCapabilities()
    }

    func displayReports() -> AsyncThrowingStream<IOSCoreDeviceDisplayReport, any Error> {
        client.displayReports()
    }

    func hingeAngles() -> AsyncThrowingStream<IOSHingeAngleSample, any Error> {
        client.hingeAngles()
    }

    func deviceMotionStates() -> AsyncThrowingStream<IOSDeviceMotionStateSample, any Error> {
        client.deviceMotionStates()
    }

    func apply(_ control: IOSVirtualMachineControl) async throws {
        try await writer.apply(control)
    }

    var screenMap: IOSCoreDeviceScreenMap? { client.screenMap }

    func close() {
        writer.close()
        client.close()
    }
}

/// The host authority for a foldable simulator: which panel is lit, its upright geometry, and the
/// fold itself.
///
/// Hinge samples and display reports stream in for the life of the Session and feed
/// `IOSLitPanelSettle`, the lit-panel rule Device Hub applies; a read, a geometry or a change only
/// reports a panel once that machine settles. The lit panel's geometry joins the device type's
/// panel shape with the rotation the guest reports for it, and every settled change of panel or
/// rotation is pushed to the geometry observer. A change sweeps the hinge Device Hub-style, sets
/// the device orientation of a pose, confirms the hinge reached its target from the guest's own
/// reading and waits, bounded, for the expected panel to light.
actor IOSHostFoldController {
    struct Timing: Sendable {
        /// Readings must settle this soon for a status read.
        var readSettleTimeoutNanoseconds: UInt64 = 3_000_000_000
        /// After a sweep, the guest's hinge reading must reach the target this soon.
        var hingeReachTimeoutNanoseconds: UInt64 = 3_000_000_000
        /// After the hinge reached its target, the expected panel must light this soon. SpringBoard
        /// takes seconds to swap panels; the settle machine's own timeout bounds an oscillation.
        var panelSettleTimeoutNanoseconds: UInt64 = 8_000_000_000
        var pollNanoseconds: UInt64 = 50_000_000
        /// Device Hub plays its slider at 60 Hz.
        var sweepFrameNanoseconds: UInt64 = 16_666_667
        /// A guest reading this close to the target counts as reached. Measured on iPhone Duo
        /// (Xcode 27.2): 110° reads 108.8°–109.6°, 70° reads 69.2°, 130° reads 128.3°–132.5°.
        /// Below `DevicePosePreset.matchToleranceDegrees`, so a reached pose is reported by name.
        var hingeReachToleranceDegrees = 5.0
        /// How long an orientation this Session set wins over the guest's motion state, which
        /// lags a set; past it, the reading wins again.
        var orientationConfirmSeconds: TimeInterval = 3
        /// A reading stream that ends again soon after the last one ended signals observers only
        /// after this delay, doubling up to `monitorEndBackoffMaxNanoseconds`; a stream that
        /// delivers a fresh reading resets it. Keeps a CoreDevice that ends its streams right away
        /// from turning "ended → re-read → subscribe → ended" into a loop.
        var monitorEndBackoffNanoseconds: UInt64 = 1_000_000_000
        var monitorEndBackoffMaxNanoseconds: UInt64 = 30_000_000_000
    }

    private let hardware: any IOSFoldHardware
    private let layout: IOSFoldPanelLayout
    private let timing: Timing
    private let now: @Sendable () -> TimeInterval
    /// Owns every wait (poll, sweep frame, backoff, settle re-check); `now` stays the host uptime
    /// that the guest's samples are stamped with, so the two must advance together in a test.
    private let clock: any RuntimeClock
    private var settle: IOSLitPanelSettle
    private var latestAngle: Double?
    private var latestReport: IOSCoreDeviceDisplayReport?
    /// The device orientation this Session last set. It wins over the reported rotation, which
    /// follows the interface and stays put while the foreground app locks its orientation.
    private var orientation: DevicePhysicalOrientation?
    /// The physical orientation the guest's motion provider reports, set from anywhere (Device
    /// Hub included); it wins over the one this Session set. Nil when the provider has none.
    private var reportedOrientation: DevicePhysicalOrientation?
    /// The last orientation any motion state stream read, kept when the stream ends, so the
    /// first reading of a new subscription can tell a change from the same value sent again.
    private var lastMotionReading: DevicePhysicalOrientation?
    /// An orientation this Session just set, until the guest reports it (or the deadline, host
    /// uptime, passes): the motion state lags a set by a few seconds, and its stale reading must
    /// not undo the change.
    private var pendingOrientation: (orientation: DevicePhysicalOrientation, deadline: TimeInterval)?
    private var hingeVerified = false
    private var readsMotionState = false
    private var monitors: [Task<Void, Never>] = []
    /// Tells a late end of a replaced subscription from the end of the current one.
    private var monitorGeneration: UInt64 = 0
    private var monitorFailure: (any Error)?
    /// Reading streams that ended in a row without a fresh reading in between.
    private var monitorEndStreak = 0
    /// The delayed "a stream ended" signal of a repeated end.
    private var pendingEndSignal: Task<Void, Never>?
    private var isClosed = false
    private var geometryObserver: (@Sendable (ScreenGeometry) -> Void)?
    private var hingeObserver: (@Sendable (Double) -> Void)?
    private var publishedGeometry: ScreenGeometry?
    private var pendingEvaluation: Task<Void, Never>?
    /// Open `changes()` streams, told about every reading and every change this Session makes.
    private var changeSubscribers = DeviceFoldChangeSubscribers()

    init(
        hardware: any IOSFoldHardware,
        layout: IOSFoldPanelLayout = .iPhoneDuo,
        policy: IOSLitPanelSettle.Policy = .init(),
        timing: Timing = .init(),
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.clock = clock
        self.hardware = hardware
        self.layout = layout
        self.timing = timing
        self.now = now
        settle = IOSLitPanelSettle(layout: layout, policy: policy)
    }

    /// Sleeps `nanoseconds` on `clock` (cancellable, like `Task.sleep`).
    private static func sleep(on clock: any RuntimeClock, nanoseconds: UInt64) async throws {
        try await clock.sleep(for: .nanoseconds(Int64(clamping: nanoseconds)))
    }

    func state() async throws -> DeviceFoldState {
        try await startMonitoring()
        let panel = try await settledPanel(
            expecting: nil,
            timeoutNanoseconds: timing.readSettleTimeoutNanoseconds
        )
        return try foldState(panel)
    }

    /// Upright geometry of the lit panel, once the lit panel is settled and reported.
    ///
    /// Right after boot the hinge reading settles the panel before the guest's first display
    /// report arrives; the geometry needs that report (rotation), so it is awaited within the
    /// same read budget instead of failing the first read.
    func screenGeometry() async throws -> ScreenGeometry {
        try await startMonitoring()
        let deadline = now() + Double(timing.readSettleTimeoutNanoseconds) / 1_000_000_000
        var panel = try await settledPanel(
            expecting: nil,
            timeoutNanoseconds: timing.readSettleTimeoutNanoseconds
        )
        while latestReport?.display(screenID: layout.screenID(of: panel)) == nil, now() < deadline {
            try await Self.sleep(on: clock, nanoseconds: timing.pollNanoseconds)
            try throwIfMonitorFailed()
            if case let .settled(current, _) = settle.state(at: now()) {
                panel = current
            }
        }
        return try screenGeometry(panel)
    }

    /// Starts the readings and calls `observer` with every settled change of lit panel or
    /// rotation (the current geometry first), until `close()`.
    /// Calls `observer` with every hinge reading the guest reports (videos record them), and now
    /// with the latest one, when there is one.
    func observeHinge(_ observer: @escaping @Sendable (Double) -> Void) async throws {
        hingeObserver = observer
        try await startMonitoring()
        if let latestAngle { observer(latestAngle) }
    }

    func observeGeometry(_ observer: @escaping @Sendable (ScreenGeometry) -> Void) async throws {
        geometryObserver = observer
        publishedGeometry = nil
        try await startMonitoring()
        evaluateGeometry()
    }

    /// An unselected integrated panel just drew a live framebuffer frame (`nativePixelSize`).
    /// When closing onto the cover or opening upright, this confirms the panel lit seconds before
    /// CoreDevice's `Display.active` catches up. Held sideways (e.g. a 70° tent opened to 110°),
    /// the guest briefly renders the inner panel and then keeps the cover lit (measured
    /// on iPhone Duo), so sideways inner draws do not override the display report.
    /// `drawnAt`: when the frame was drawn, on the `now` clock (system uptime); nil is now.
    func observePanelDrawn(nativePixelSize: ScreenPixelSize, at drawnAt: TimeInterval? = nil) {
        guard !isClosed,
              let screenID = hardware.screenMap?.screenID(matchingNativePixelSize: nativePixelSize),
              let panel = layout.panel(screenID: screenID)
        else { return }
        if panel == .inner, !isUprightForInnerConfirmation() {
            return
        }
        let at = drawnAt ?? now()
        settle.observe(panelDrawn: panel, at: at)
        IOSSimulatorLog.runtime.debug(
            "Fold panel drawn confirmed panel=\(panel.rawValue, privacy: .private) uptime=\(at, privacy: .public) state=\(Self.describe(self.settle.state(at: at)), privacy: .private)"
        )
        evaluateGeometry()
        changeSubscribers.signal()
    }

    private func isUprightForInnerConfirmation() -> Bool {
        let current = physicalOrientation(.cover)
        return current == .portrait || current == .portraitUpsideDown
    }

    func change(_ request: DeviceFoldChangeRequest) async throws -> DeviceFoldState {
        try await startMonitoring()
        let target = request.target
        let current = try await settledPanel(
            expecting: nil,
            timeoutNanoseconds: timing.readSettleTimeoutNanoseconds
        )
        let expected = target.expectedPosture.map(Self.panel)
        // The guest switches panels on the way out of (or into) the closed fold, with hysteresis:
        // a cover-lit pose is reached opening from 0°, and so is the inner panel from a partly
        // open cover (measured, Xcode 27.2: from a 70° tent, 110° keeps the cover lit, and from
        // 0° it lights the inner panel).
        let passesThroughClosed = (target.isReachedFromClosed && current == .inner)
            || (expected == .inner && current == .cover
                && (latestAngle ?? 0) > settle.policy.closedAtOrBelowDegrees)
        if passesThroughClosed {
            // Coming down from open keeps the inner panel lit well below a cover-lit pose's angle.
            try await moveHinge(to: DeviceFoldTarget.foldedAngleDegrees, sweepMilliseconds: request.sweepMilliseconds)
            _ = try await settledPanel(
                expecting: .cover,
                timeoutNanoseconds: timing.panelSettleTimeoutNanoseconds
            )
        }
        let litBeforeSweep: IOSFoldPanel = passesThroughClosed ? .cover : current
        let changesPanel = expected.map { $0 != litBeforeSweep } ?? false
        var wanted = request.orientation
        if changesPanel, let held = orientation, held != .portrait {
            // Held on its side (a tent), the device keeps the cover lit when it opens, even flat
            // to 130° (measured, Xcode 27.2): stand it upright before moving to another panel.
            try await setOrientation(.portrait)
            // A change that names no orientation leaves the device held as it was: it turns back
            // once the new panel is lit.
            wanted = wanted ?? held
        }
        // Without a panel to light on the way, the device turns while the hinge sweeps, as a
        // hand does; a new panel must light upright first, so the turn then follows it. Turned
        // at the closed fold on the way to a tent, the guest lights the inner panel for a moment
        // about a second after the cover settles (measured, Xcode 27.2): it turns after the sweep.
        let turnsWhileSweeping = !changesPanel && !passesThroughClosed
        if turnsWhileSweeping, let wanted {
            try await setOrientation(wanted)
        }
        try await moveHinge(to: target.angleDegrees, sweepMilliseconds: request.sweepMilliseconds)
        if let expected {
            _ = try await settledPanel(
                expecting: expected,
                timeoutNanoseconds: timing.panelSettleTimeoutNanoseconds
            )
        }
        if !turnsWhileSweeping, let wanted {
            try await setOrientation(wanted)
        }
        let reached = try await settledPanel(
            expecting: expected,
            timeoutNanoseconds: timing.panelSettleTimeoutNanoseconds
        )
        return try foldState(reached)
    }

    /// Applies a continuous drive at once: the hinge with no sweep and no wait for a panel, or
    /// the orientation. The geometry observer reports any panel the guest lights afterwards.
    func drive(_ drive: DeviceFoldDrive) async throws {
        try await startMonitoring()
        switch drive {
        case let .hinge(degrees):
            let started = now()
            try await hardware.apply(.hinge(degrees: degrees))
            IOSSimulatorLog.runtime.debug(
                "Fold drive applied degrees=\(degrees, privacy: .public) applyMs=\((self.now() - started) * 1_000, privacy: .public)"
            )
            // The commanded angle marks the fold as moving right away, so a panel the guest
            // lights on the way is published only once it settles (the readings follow).
            settle.observe(angleDegrees: degrees, at: now())
            evaluateGeometry()
            changeSubscribers.signal()
        }
    }

    /// Turns the foldable through its orientation control, keeping the turn with the hinge
    /// readings (the reported rotation follows the interface, not the device).
    func setOrientation(_ wanted: DevicePhysicalOrientation) async throws {
        try await startMonitoring()
        try await hardware.apply(.orientation(try Self.control(for: wanted)))
        orientation = wanted
        changeSubscribers.signal()
        if readsMotionState {
            let seconds = timing.orientationConfirmSeconds
            pendingOrientation = (wanted, now() + seconds)
            // Unconfirmed past the deadline, the reading wins again: publish it.
            let clock = clock
            Task { [weak self] in
                do {
                    try await Self.sleep(on: clock, nanoseconds: UInt64(seconds * 1_000_000_000) + 10_000_000)
                } catch is CancellationError {
                    return
                } catch {
                    IOSSimulatorLog.runtime.debug(
                        "Orientation confirm wait ended early; error=\(String(describing: error), privacy: .private)"
                    )
                    return
                }
                await self?.evaluateGeometry()
            }
        }
        evaluateGeometry()
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        stopMonitoring()
        pendingEvaluation?.cancel()
        pendingEvaluation = nil
        pendingEndSignal?.cancel()
        pendingEndSignal = nil
        geometryObserver = nil
        changeSubscribers.finishAll()
        hardware.close()
    }

    // MARK: Change signal

    /// "The fold may have changed", for observers that re-read `state()` on a signal: every
    /// hinge reading, display report and physical orientation change the CoreDevice streams push
    /// (Device Hub's slider and picker included), every change this Session makes, and the end of
    /// a reading stream (the next read subscribes again). No device round trip: the readings are
    /// already streamed in. The lit panel settles by time after the last reading, which
    /// `state()` waits for. Ends with `close()`; fails `capability_unavailable` without a hinge.
    func changes() async throws -> AsyncStream<Void> {
        try await startMonitoring()
        // `close()` may have run while this waited: `finishAll()` is behind us, so a subscriber
        // added now would never end (and its observer would hold the Session's lease).
        guard !isClosed else {
            IOSSimulatorLog.runtime.debug("Fold change signal requested while the Session closed; ended at once")
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            continuation.finish()
            return stream
        }
        let subscriber = changeSubscribers.add()
        let id = subscriber.id
        subscriber.continuation.onTermination = { [weak self] _ in
            Task { await self?.removeChangeSubscriber(id) }
        }
        return subscriber.stream
    }

    private func removeChangeSubscriber(_ id: UInt64) {
        changeSubscribers.remove(id)
    }

    // MARK: Readings

    private func startMonitoring() async throws {
        guard !isClosed else {
            throw TrailError(code: .runnerUnavailable, message: "The iOS Simulator Session is shutting down.")
        }
        if !hingeVerified {
            let capabilities = try await hardware.motionCapabilities()
            guard capabilities.hingeAngle else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "This device has no hinge to read or move.",
                    details: [.init(key: "capability", value: "fold")]
                )
            }
            // `close()` may have run while this waited: never subscribe on closed hardware.
            guard !isClosed else {
                throw TrailError(code: .runnerUnavailable, message: "The iOS Simulator Session is shutting down.")
            }
            hingeVerified = true
            readsMotionState = capabilities.deviceMotionState
        }
        guard monitors.isEmpty else { return }
        monitorFailure = nil
        monitorGeneration += 1
        let generation = monitorGeneration
        let hinge = hardware.hingeAngles()
        let reports = hardware.displayReports()
        let motionStates = readsMotionState ? hardware.deviceMotionStates() : nil
        monitors = [
            Task { [weak self] in
                do {
                    // Each new subscription sends the current reading first: it is not a change.
                    var first = true
                    for try await sample in hinge {
                        await self?.observe(sample, first: first)
                        first = false
                    }
                    await self?.monitorEnded(stream: "hinge", generation: generation, error: nil)
                } catch {
                    await self?.monitorEnded(stream: "hinge", generation: generation, error: error)
                }
            },
            Task { [weak self] in
                do {
                    var first = true
                    for try await report in reports {
                        await self?.observe(report, first: first)
                        first = false
                    }
                    await self?.monitorEnded(stream: "display", generation: generation, error: nil)
                } catch {
                    await self?.monitorEnded(stream: "display", generation: generation, error: error)
                }
            },
        ]
        // Enrichment only: if it ends, orientation falls back to what this Session set and the
        // reported rotation, and the fold keeps working.
        if let motionStates {
            monitors.append(Task { [weak self] in
                do {
                    var first = true
                    for try await sample in motionStates {
                        await self?.observe(sample, first: first)
                        first = false
                    }
                    await self?.motionStateEnded(generation: generation, error: nil)
                } catch {
                    await self?.motionStateEnded(generation: generation, error: error)
                }
            })
        }
    }

    /// `first`: the reading a new subscription sends first, the current value. It signals only when
    /// it differs from what this Session already knew (it changed while no stream was open); the
    /// same value again is no change, and signalling it would make every re-subscription look like
    /// one (a stream that keeps ending would loop re-reads).
    private func observe(_ sample: IOSHingeAngleSample, first: Bool) {
        IOSSimulatorLog.runtime.debug(
            "Hinge reading degrees=\(sample.degrees, privacy: .public) uptime=\(sample.uptime, privacy: .public) first=\(first, privacy: .public)"
        )
        let changed = latestAngle != sample.degrees
        latestAngle = sample.degrees
        hingeObserver?(sample.degrees)
        settle.observe(angleDegrees: sample.degrees, at: sample.uptime)
        evaluateGeometry()
        signalReading(first: first, changed: changed)
    }

    private func signalReading(first: Bool, changed: Bool) {
        if !first {
            // A live stream: repeated ends are no longer "in a row".
            monitorEndStreak = 0
        }
        guard !first || changed else { return }
        changeSubscribers.signal()
    }

    private func observe(_ sample: IOSDeviceMotionStateSample, first: Bool) {
        // The current orientation (`propertyA`) tracked every pose and Device Hub change measured
        // on iPhone Duo; the second field did not follow the same values. A flat or unknown
        // reading keeps the last upright one.
        let physical: DevicePhysicalOrientation?
        switch sample.orientation {
        case .faceUp, .faceDown: physical = reportedOrientation
        case .unknown: physical = nil
        default: physical = sample.orientation
        }
        if let pending = pendingOrientation, physical == pending.orientation {
            pendingOrientation = nil
        }
        let changed = physical != lastMotionReading
        lastMotionReading = physical
        guard physical != reportedOrientation else {
            if !first { monitorEndStreak = 0 }
            return
        }
        reportedOrientation = physical
        evaluateGeometry()
        signalReading(first: first, changed: changed)
    }

    private func motionStateEnded(generation: UInt64, error: (any Error)?) {
        guard generation == monitorGeneration, !(error is CancellationError) else { return }
        // The whole subscription already ended (`monitorEnded`): the next one sends the motion
        // state again, and its end is signalled (with its backoff) there.
        guard !monitors.isEmpty else { return }
        IOSSimulatorLog.runtime.debug(
            "Device motion state stream ended; orientation falls back to the Session's; cause=\(error.map { String(describing: $0) } ?? "finished", privacy: .private)"
        )
        reportedOrientation = nil
        evaluateGeometry()
        // Within a run of ends with no fresh reading, the monitor end's backoff signals instead:
        // an immediate signal here would keep the re-subscription loop going.
        guard monitorEndStreak == 0 else { return }
        changeSubscribers.signal()
    }

    private func observe(_ report: IOSCoreDeviceDisplayReport, first: Bool) {
        let changed = latestReport != report
        latestReport = report
        let at = now()
        settle.observe(report: report, at: at)
        if changed {
            // Which panel the guest says is active, and each backlight, against the hinge readings:
            // the timeline that tells when the lit panel really changed.
            let panels = report.integrated
                .map { "\($0.screenID.map(String.init) ?? "-"):\($0.isActive.map(String.init(describing:)) ?? "-")/\($0.backlight.map(String.init(describing:)) ?? "-")" }
                .joined(separator: ",")
            IOSSimulatorLog.runtime.debug(
                "Display report panels=\(panels, privacy: .private) uptime=\(at, privacy: .public) state=\(Self.describe(self.settle.state(at: at)), privacy: .private)"
            )
        }
        evaluateGeometry()
        signalReading(first: first, changed: changed)
    }

    /// Publishes the lit panel's geometry when it settles on a new panel or rotation. While the
    /// panel is transitioning, it looks again once the settle window has passed: the machine
    /// settles by time as well as by readings.
    private func evaluateGeometry() {
        guard let geometryObserver, !isClosed else { return }
        guard case let .settled(panel, _) = settle.state(at: now()) else {
            scheduleEvaluation()
            return
        }
        let geometry: ScreenGeometry
        do {
            geometry = try screenGeometry(panel)
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Lit-panel geometry unavailable; panel=\(panel, privacy: .private) cause=\(error: error)"
            )
            return
        }
        guard geometry != publishedGeometry else { return }
        publishedGeometry = geometry
        geometryObserver(geometry)
    }

    private func scheduleEvaluation() {
        pendingEvaluation?.cancel()
        let delay = UInt64(max(0.05, settle.policy.settleSeconds) * 1_000_000_000) + 50_000_000
        let clock = clock
        pendingEvaluation = Task { [weak self] in
            do {
                try await Self.sleep(on: clock, nanoseconds: delay)
            } catch is CancellationError {
                return
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Fold geometry evaluation wait ended early; error=\(String(describing: error), privacy: .private)"
                )
                return
            }
            await self?.evaluateGeometry()
        }
    }

    /// A stream that ends leaves the readings stale: a wait in flight fails with the cause, and
    /// the next read or change subscribes again (each stream sends the current state first).
    private func monitorEnded(stream: String, generation: UInt64, error: (any Error)?) {
        guard !isClosed, !monitors.isEmpty, generation == monitorGeneration else { return }
        if error is CancellationError { return }
        IOSSimulatorLog.runtime.debug(
            "Fold monitor stream ended; stream=\(stream, privacy: .private) cause=\(error.map { String(describing: $0) } ?? "finished", privacy: .private)"
        )
        monitorFailure = error ?? TrailError(
            code: .deviceNotReady,
            message: "The iOS Simulator stopped reporting the fold.",
            retryable: true,
            details: [.init(key: "stream", value: stream)]
        )
        stopMonitoring()
        // Observers read again: the read subscribes again or reports why it cannot. A stream that
        // ends again before any fresh reading waits a growing delay first, so a CoreDevice that
        // ends its streams right away cannot loop re-reads.
        monitorEndStreak += 1
        pendingEndSignal?.cancel()
        pendingEndSignal = nil
        guard monitorEndStreak > 1 else {
            changeSubscribers.signal()
            return
        }
        let exponent = min(monitorEndStreak - 2, 16)
        let delay = min(
            timing.monitorEndBackoffNanoseconds << UInt64(exponent),
            timing.monitorEndBackoffMaxNanoseconds
        )
        IOSSimulatorLog.runtime.debug(
            "Fold monitor ended again without a fresh reading; signalling observers later; streak=\(self.monitorEndStreak, privacy: .public) delayMs=\(delay / 1_000_000, privacy: .public)"
        )
        let clock = clock
        pendingEndSignal = Task { [weak self] in
            do {
                try await Self.sleep(on: clock, nanoseconds: delay)
            } catch is CancellationError {
                // Replaced by a newer end, or the Session closed: that one decides.
                return
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Fold monitor end signal wait failed; signalling now; cause=\(String(describing: error), privacy: .private)"
                )
            }
            await self?.signalMonitorEnd()
        }
    }

    private func signalMonitorEnd() {
        pendingEndSignal = nil
        guard !isClosed else { return }
        changeSubscribers.signal()
    }

    private func stopMonitoring() {
        monitors.forEach { $0.cancel() }
        monitors = []
    }

    private func throwIfMonitorFailed() throws {
        guard let monitorFailure else { return }
        self.monitorFailure = nil
        throw monitorFailure
    }

    /// Waits until the settle machine names a panel (`expecting` it, when given).
    private func settledPanel(expecting expected: IOSFoldPanel?, timeoutNanoseconds: UInt64) async throws -> IOSFoldPanel {
        let deadline = now() + Double(timeoutNanoseconds) / 1_000_000_000
        var last = settle.state(at: now())
        while true {
            try throwIfMonitorFailed()
            last = settle.state(at: now())
            if case let .settled(panel, _) = last, expected == nil || panel == expected {
                return panel
            }
            guard now() < deadline else { break }
            try await Self.sleep(on: clock, nanoseconds: timing.pollNanoseconds)
        }
        // A read names the panel it can: a hinge dragged slowly keeps the fold moving past any
        // deadline, and failing the read then would fail every observer of a healthy device.
        if expected == nil, let panel = settle.bestKnownPanel {
            IOSSimulatorLog.runtime.debug(
                "Lit panel unsettled at the read deadline; reporting the best-known panel=\(panel, privacy: .private) state=\(Self.describe(last), privacy: .private)"
            )
            return panel
        }
        var details: [TrailErrorDetail] = [.init(key: "state", value: Self.describe(last))]
        if let expected {
            details.append(.init(key: "expectedPanel", value: expected.rawValue))
        }
        throw TrailError(
            code: .timeout,
            message: expected == nil
                ? "The lit panel of the foldable did not settle in time."
                : "The foldable did not light the expected panel in time.",
            retryable: true,
            details: details
        )
    }

    // MARK: Hinge

    /// Plays a Device Hub-style sweep (ease-out, 60 Hz, paced by elapsed time so slow reports
    /// never stretch it), then waits for the guest's reading to reach the target.
    private func moveHinge(to target: Double, sweepMilliseconds: UInt64) async throws {
        let start = latestAngle ?? target
        let duration = Double(sweepMilliseconds) / 1_000
        if duration > 0, abs(target - start) > timing.hingeReachToleranceDegrees {
            let began = now()
            while true {
                let progress = min(1, (now() - began) / duration)
                let eased = 1 - pow(1 - progress, 3)
                try await hardware.apply(.hinge(degrees: start + (target - start) * eased))
                if progress >= 1 { break }
                try await Self.sleep(on: clock, nanoseconds: timing.sweepFrameNanoseconds)
            }
        } else {
            try await hardware.apply(.hinge(degrees: target))
        }
        let deadline = now() + Double(timing.hingeReachTimeoutNanoseconds) / 1_000_000_000
        while true {
            try throwIfMonitorFailed()
            if let latestAngle, abs(latestAngle - target) <= timing.hingeReachToleranceDegrees {
                return
            }
            guard now() < deadline else { break }
            try await Self.sleep(on: clock, nanoseconds: timing.pollNanoseconds)
        }
        throw TrailError(
            code: .timeout,
            message: "The foldable's hinge did not reach the requested angle in time.",
            retryable: true,
            details: [
                .init(key: "targetDegrees", value: String(target)),
                .init(key: "readingDegrees", value: latestAngle.map { String($0) } ?? "none"),
            ]
        )
    }

    // MARK: Mapping

    private func foldState(_ panel: IOSFoldPanel) throws -> DeviceFoldState {
        try DeviceFoldState(
            posture: Self.posture(panel),
            hingeAngleDegrees: latestAngle,
            displayIdentifier: layout.screenID(of: panel),
            panelCount: try panelCount(),
            orientation: physicalOrientation(panel),
            // The iPhone Duo lights its cover half open, so it holds every pose (the tent too).
            supportedPoses: DevicePose.allCases
        )
    }

    private func screenGeometry(_ panel: IOSFoldPanel) throws -> ScreenGeometry {
        let screenID = layout.screenID(of: panel)
        guard let spec = hardware.screenMap?.integratedPanels[screenID] else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Simulator device type does not declare the lit panel's shape.",
                details: [.init(key: "screenId", value: String(screenID))]
            )
        }
        guard let display = latestReport?.display(screenID: screenID) else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The iOS Simulator has not reported the lit panel yet.",
                retryable: true,
                details: [.init(key: "screenId", value: String(screenID))]
            )
        }
        return try IOSFoldScreenGeometry.geometry(
            spec: spec,
            posture: Self.posture(panel),
            panelCount: try panelCount(),
            rotation: display.rotation,
            physicalOrientation: physicalOrientation(panel)
        )
    }

    private func panelCount() throws -> Int {
        let panels = hardware.screenMap?.integratedPanels.count
            ?? latestReport?.integrated.filter { layout.panel(screenID: $0.screenID) != nil }.count
            ?? 0
        guard panels > 1 else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator reports fewer than two integrated panels.",
                details: [.init(key: "capability", value: "fold")]
            )
        }
        return panels
    }

    private func physicalOrientation(_ panel: IOSFoldPanel) -> DevicePhysicalOrientation? {
        if let pending = pendingOrientation {
            if now() < pending.deadline { return pending.orientation }
            pendingOrientation = nil
        }
        return reportedOrientation ?? orientation ?? latestReport?
            .display(screenID: layout.screenID(of: panel))
            .map { Self.deviceOrientation(for: $0.rotation, on: panel) }
    }

    private static func posture(_ panel: IOSFoldPanel) -> DevicePosture {
        panel == .cover ? .folded : .unfolded
    }

    /// The device orientation a panel's reported interface rotation stands for. The two panels
    /// face opposite ways and the inner one is mounted a quarter turn from the device's portrait,
    /// so they read differently. Measured on iPhone Duo (Xcode 27.2):
    /// - inner: device portrait (open wide) reports `rot90`, landscape-left (open tall, laptop)
    ///   reports `rot0`;
    /// - cover: device portrait reports `rot0`, landscape-left (tent, app in front) `rot90`.
    /// The remaining quarter turns follow by order. The rotation follows the interface, so an app
    /// that does not rotate (or the home screen) reads as its own interface orientation.
    static func deviceOrientation(
        for rotation: IOSCoreDeviceDisplayRotation,
        on panel: IOSFoldPanel
    ) -> DevicePhysicalOrientation {
        switch (rotation, panel) {
        case (.rot0, .cover), (.rot90, .inner): .portrait
        case (.rot90, .cover), (.rot0, .inner): .landscapeLeft
        case (.rot180, .cover), (.rot270, .inner): .portraitUpsideDown
        case (.rot270, .cover), (.rot180, .inner): .landscapeRight
        }
    }

    private static func panel(_ posture: DevicePosture) -> IOSFoldPanel {
        posture == .folded ? .cover : .inner
    }

    static func control(for orientation: DevicePhysicalOrientation) throws -> IOSVirtualMachineOrientation {
        switch orientation {
        case .portrait: return .portrait
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        case .faceUp, .faceDown, .unknown:
            throw TrailError(
                code: .invalidArgument,
                message: "The simulator orientation control cannot set this orientation.",
                details: [.init(key: "orientation", value: orientation.rawValue)]
            )
        }
    }

    private static func describe(_ state: IOSLitPanelState) -> String {
        switch state {
        case let .settled(panel, basis): "settled-\(panel.rawValue)-\(basis)"
        case let .transitioning(pending): "transitioning-\(pending)"
        }
    }
}

/// Upright geometry of a foldable's lit panel, from the device type's panel shape and the rotation
/// the guest reports for that panel.
enum IOSFoldScreenGeometry {
    /// Clockwise quarter turns that bring the panel's native buffer upright. The reported
    /// rotation is already relative to the panel's native buffer (its mounting included).
    /// Measured on iPhone Duo (Xcode 27.2): the inner panel's wide interface reports `rot90`
    /// over its tall 2007×2853 buffer, and a clockwise quarter turn of that buffer is upright.
    static func contentRotation(
        rotation: IOSCoreDeviceDisplayRotation,
        spec: IOSIntegratedPanelSpec
    ) -> Int {
        quarterTurns(rotation)
    }

    static func geometry(
        spec: IOSIntegratedPanelSpec,
        posture: DevicePosture,
        panelCount: Int,
        rotation: IOSCoreDeviceDisplayRotation,
        physicalOrientation: DevicePhysicalOrientation?
    ) throws -> ScreenGeometry {
        let turns = contentRotation(rotation: rotation, spec: spec)
        let native = spec.nativePixelSize
        let upright = try turns % 2 == 1
            ? ScreenPixelSize(width: native.height, height: native.width)
            : native
        return try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(upright.width) / spec.scale,
                height: Double(upright.height) / spec.scale
            ),
            pixelSize: upright,
            scale: spec.scale,
            devicePhysicalOrientation: physicalOrientation,
            display: ScreenDisplay(
                identifier: spec.screenID,
                panelCount: panelCount,
                posture: posture,
                nativePixelSize: native,
                contentRotation: turns
            )
        )
    }

    private static func quarterTurns(_ rotation: IOSCoreDeviceDisplayRotation) -> Int {
        switch rotation {
        case .rot0: 0
        case .rot90: 1
        case .rot180: 2
        case .rot270: 3
        }
    }
}
