import CoreVideo
import Foundation
import Observation
import TrailClient
import TrailLogging

/// What a `MirrorStreamSession` needs from its app: the stream, a daemon to reach, the finite
/// fallback for a command the stream could not carry, and how a failure reads.
public protocol MirrorStreamHosting: MirrorStreamOpening {
    /// Makes sure the daemon answers (starting it where this app may), before the stream opens
    /// and after a failure.
    func ensureDaemon() async throws
    /// Performs a command that has not been sent because the stream was unavailable.
    /// Throws when there is no finite equivalent (a live drive: the next value supersedes it).
    func performFinite(_ command: ScreenStreamCommand, deviceID: String, after error: any Error) async throws
    func classify(_ error: any Error) -> MirrorStreamFailure
}

protocol MirrorCommandStream: Sendable {
    func sendCommand(_ command: ScreenStreamCommand) async throws
}

extension ScreenStreamPipeline: MirrorCommandStream {}

extension MirrorStreamHosting {
    public func classify(_ error: any Error) -> MirrorStreamFailure {
        MirrorStreamFailure(error)
    }
}

/// One device's live screen: opens the stream through its host, reconnects with backoff, feeds
/// the display layer and sends input. Trail Desktop and Trail Mobile share it; each app hosts the
/// display layer and words the states for its people.
@MainActor
@Observable
public final class MirrorStreamSession {
    public private(set) var state: ScreenStreamPresentationState = .idle
    public private(set) var opened: MirrorStreamOpened?
    public private(set) var geometry: MirrorStreamGeometry?
    /// The daemon starts a new epoch on every geometry change, a turn that keeps the frame size
    /// included (landscape left to right): the screen geometry is re-read on each one.
    private var geometryEpoch: UInt64?
    /// A new epoch's geometry, held until that epoch's first frame: the picture keeps the last
    /// frame at its own size and turn, and both change together with the frame that carries
    /// them (a turn applied before or after its frames drew the picture squeezed or sideways).
    private var pendingGeometry: (geometry: MirrorStreamGeometry, epoch: UInt64)?
    /// The geometry of the last decoded frame, whatever the display layer did with it: the 3D
    /// mirror draws every decoded frame and turns it by its own epoch's turn.
    public private(set) var decodedFrameGeometry: MirrorStreamGeometry?
    public private(set) var metrics: MirrorStreamMetrics?
    /// True from the first decoded frame until the display is flushed; reconnects keep showing
    /// the last frame, so the screen placeholder never flashes over a live picture.
    public private(set) var hasPresentedFrame = false
    /// From a visibility pause until the reopened stream's first frame: the last frame on screen
    /// is not live, and the canvas blurs it.
    public private(set) var isPausedForVisibility = false
    public let displayBridge: VideoDisplayBridge
    /// Each client's shape and color on this device's mirror (touches, ring and pill).
    public let driverAppearances = DriverAppearanceRegistry()
    /// Touches someone else dispatched on the device, for the 2D and 3D mirrors to draw.
    public let remoteTouches: MirrorRemoteTouches

    public let deviceID: String
    private let host: any MirrorStreamHosting
    private let pipeline = ScreenStreamPipeline()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var draining: Task<Void, Never>?
    @ObservationIgnored private var maximumFramesPerSecond: Int?
    @ObservationIgnored private var rateChange: Task<Void, Never>?
    @ObservationIgnored private var shouldRun = false
    private let requiresVisibleSurface: Bool
    @ObservationIgnored private lazy var visibility = MirrorVisibility { [weak self] hidden in
        self?.visibilityChanged(hidden: hidden)
    }
    /// Time-to-first-frame is measured from the workspace activation that asked for this stream.
    private var firstFrameOrigin: ContinuousClock.Instant?
    /// Samples reaching the display in the current window, for the cadence the log reports
    /// (`recordCadence`): what a viewer sees, measured where it is drawn.
    private var cadence = SampleCadence()
    private var geometryChangeHandler: (@MainActor @Sendable (MirrorStreamGeometry) -> Void)?
    /// The geometry shown when the stream was suspended. The reopened stream arrives with a new
    /// epoch; if its geometry is the same, the screen and shell did not change and are not re-read
    /// (re-reading drops and reloads the shell, which flickers on every return from the strip).
    @ObservationIgnored private var suspendedGeometry: MirrorStreamGeometry?
    private var frameHandler: (@MainActor (CVPixelBuffer) -> Void)?
    /// The last picture decoded for `frameHandler` (the 3D mirror), whose 2D layer may sit hidden and unsynchronized:
    /// `currentPicture` falls back to it.
    @ObservationIgnored var lastDecodedFrame: CVPixelBuffer?
    private var companionFrameHandler: (@MainActor (CVPixelBuffer) -> Void)?

    public init(deviceID: String, host: any MirrorStreamHosting, requiresVisibleSurface: Bool = false) {
        self.deviceID = deviceID
        self.host = host
        self.requiresVisibleSurface = requiresVisibleSurface
        remoteTouches = MirrorRemoteTouches(appearances: driverAppearances)
        displayBridge = VideoDisplayBridge()
        displayBridge.onSynchronizationRequired { [weak self] generation in
            self?.displayTargetChanged(generation: generation)
        }
    }

    public func start(measuringFrom origin: ContinuousClock.Instant = .now) {
        shouldRun = true
        openIfWanted(measuringFrom: origin)
    }

    private func limitFrames(to maximum: Int?) {
        guard maximumFramesPerSecond != maximum else { return }
        maximumFramesPerSecond = maximum
        let previous = rateChange
        rateChange = Task { [weak self, pipeline] in
            await previous?.value
            guard let self else { return }
            await pipeline.setMaximumFramesPerSecond(maximumFramesPerSecond)
        }
    }

    /// `maximumFramesPerSecond`: what this surface needs at most, for a mirror nobody is working in;
    /// nil is every picture. The stream serves the most demanding visible surface.
    public func updateVisibility(
        of surface: UUID, hidden: MirrorHiddenReason?, maximumFramesPerSecond: Int? = nil
    ) {
        visibility.update(surface, hidden: hidden, maximumFramesPerSecond: maximumFramesPerSecond)
        // The last surface to leave does not raise the rate of a stream about to pause.
        if visibility.hasVisibleSurface { limitFrames(to: visibility.maximumFramesPerSecond) }
    }

    /// Lets a backgrounding client give a pending close time to finish before OS suspension.
    public func finishVisibilityPause() async {
        await visibility.waitForPause()
        if !visibility.wantsVideo { await draining?.value }
    }

    private func openIfWanted(measuringFrom origin: ContinuousClock.Instant = .now) {
        guard shouldRun, task == nil,
              !requiresVisibleSurface || visibility.wantsVideo else { return }
        if case .failed = state { return }
        let previous = draining
        firstFrameOrigin = origin
        state = hasPresentedFrame ? .reconnecting(attempt: 0) : .connecting(attempt: 1)
        task = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await self?.runReconnectLoop()
        }
    }

    private func visibilityChanged(hidden: MirrorHiddenReason?) {
        guard requiresVisibleSurface, shouldRun else { return }
        if let hidden {
            guard task != nil else { return }
            if case .failed = state { return }
            cancelConsumption()
            suspendedGeometry = pendingGeometry?.geometry ?? geometry
            pendingGeometry = nil
            geometryEpoch = nil
            cadence = SampleCadence()
            remoteTouches.clear()
            displayBridge.freezePicture()
            displayBridge.flush(keepingDisplayedImage: true)
            state = .suspended
            isPausedForVisibility = true
            MirrorLog.stream.debug("Stream paused: \(hidden, privacy: .public) device=\(self.deviceID, privacy: .id)")
        } else {
            if state == .suspended {
                MirrorLog.stream.debug("Stream resumed: surface visible device=\(self.deviceID, privacy: .id)")
            }
            openIfWanted()
        }
    }

    private func cancelConsumption() {
        guard let task else { return }
        task.cancel()
        self.task = nil
        draining = task
    }

    public func onGeometryChange(
        _ handler: @escaping @MainActor @Sendable (MirrorStreamGeometry) -> Void
    ) {
        geometryChangeHandler = handler
    }

    /// Delivers each presented frame's pixels to `handler` (nil stops). The pipeline then
    /// decodes once for both the display layer and the consumer.
    public func onPresentedFrame(_ handler: (@MainActor (CVPixelBuffer) -> Void)?) {
        frameHandler = handler
        if handler == nil { lastDecodedFrame = nil }
        let enabled = handler != nil
        Task { [pipeline] in
            await pipeline.setDecodesFrames(enabled)
        }
    }

    /// Delivers each decoded frame of a multi-panel device's other panel (native buffer layout)
    /// while it draws during a fold; only while frames are decoded (`onPresentedFrame`).
    public func onCompanionFrame(_ handler: (@MainActor (CVPixelBuffer) -> Void)?) {
        companionFrameHandler = handler
    }

    /// Asks for a fresh keyframe on the open stream, keeping the displayed picture until it comes.
    public func resynchronize(reason: String) {
        Task { [pipeline] in
            await pipeline.resynchronize(reason: reason)
        }
    }

    public func retry() {
        cancelConsumption()
        pendingGeometry = nil
        geometryEpoch = nil
        suspendedGeometry = nil
        isPausedForVisibility = false
        remoteTouches.clear()
        displayBridge.flush(keepingDisplayedImage: true)
        state = .idle
        start()
    }

    public var lastPicture: FrozenMirrorPicture? { displayBridge.lastPicture }

    public func restorePicture(_ picture: FrozenMirrorPicture) {
        geometry = picture.geometry
        displayBridge.restorePicture(picture)
        hasPresentedFrame = true
    }

    public func stop(keepingPicture: Bool = false) async {
        shouldRun = false
        cancelConsumption()
        displayBridge.flush(keepingDisplayedImage: keepingPicture)
        if !keepingPicture { hasPresentedFrame = false }
        geometryEpoch = nil
        suspendedGeometry = nil
        isPausedForVisibility = false
        pendingGeometry = nil
        decodedFrameGeometry = nil
        state = .closed
        await draining?.value
        await pipeline.stop()
    }

    public func sendPointer(_ event: ScreenPointerEvent) async throws {
        // Input needs the stream open, not a picture in the 2D layer: a geometry change sends the
        // state back to `waitingForKeyframe` while a gesture is down, and refusing its later
        // phases here would strand that gesture in the daemon.
        guard state.acceptsInput else {
            let error = TrailClientError(
                code: .deviceNotReady,
                message: "The live screen is not ready for input.",
                retryable: true
            )
            try await recoverDaemon(after: error)
            throw error
        }
        do {
            try await pipeline.sendPointer(event)
        } catch {
            try await recoverDaemon(after: error)
            throw error
        }
    }

    public func sendCommand(_ command: ScreenStreamCommand) async throws {
        // Like a pointer phase: a hinge drive runs while the new panel's keyframe is on its way.
        try await sendCommand(command, over: state.acceptsInput ? pipeline : nil)
    }

    func sendCommand(_ command: ScreenStreamCommand, over stream: (any MirrorCommandStream)?) async throws {
        guard let stream else {
            let error = TrailClientError(
                code: .deviceNotReady,
                message: "The live screen is not ready for input.",
                retryable: true
            )
            try await recoverDaemon(after: error)
            try await host.performFinite(command, deviceID: deviceID, after: error)
            try Task.checkCancellation()
            return
        }
        do {
            try await stream.sendCommand(command)
        } catch {
            // The device may have applied the command before its reply was lost.
            try await recoverDaemon(after: error)
            throw error
        }
    }

    private func runReconnectLoop() async {
        var attempt = 0
        while shouldRun, !Task.isCancelled {
            state = attempt == 0 && !hasPresentedFrame ? .connecting(attempt: 1) : .reconnecting(attempt: attempt)
            do {
                try await host.ensureDaemon()
                try Task.checkCancellation()
                try await pipeline.consume(
                    deviceID: deviceID,
                    service: host,
                    onEvent: { [weak self] event in
                        await self?.handle(event) ?? .targetUnavailable
                    }
                )
                guard shouldRun, !Task.isCancelled else { break }
                attempt = ScreenStreamReconnectPolicy.nextAttempt(after: attempt)
            } catch is CancellationError {
                MirrorLog.stream.debug("Stream loop cancelled device=\(self.deviceID, privacy: .id)")
                break
            } catch {
                guard shouldRun, !Task.isCancelled else { break }
                attempt = ScreenStreamReconnectPolicy.nextAttempt(after: attempt)
                let mapped = host.classify(error)
                MirrorLog.stream.notice(
                    "Stream loop ended device=\(self.deviceID, privacy: .id) \(error: error)"
                )
                if !mapped.retryable {
                    state = .failed(mapped)
                    MirrorLog.stream.error("Stream failed device=\(self.deviceID, privacy: .id) code=\(mapped.technicalCode, privacy: .private) \(error: error)")
                    return
                }
                MirrorLog.stream.info("Stream reconnect scheduled device=\(self.deviceID, privacy: .id) attempt=\(attempt, privacy: .public)")
            }
            state = .reconnecting(attempt: attempt)
            do {
                try await Task.sleep(
                    for: ScreenStreamReconnectPolicy.delay(afterFailedAttempt: attempt)
                )
            } catch {
                MirrorLog.stream.debug("Stream reconnect delay cancelled")
                break
            }
        }
    }

    private func handle(
        _ event: ScreenStreamPipelineEvent
    ) async -> ScreenStreamSampleDisposition {
        guard shouldRun, !Task.isCancelled else { return .targetUnavailable }
        switch event {
        case let .opened(opened):
            self.opened = opened
            if opened.reconnected {
                displayBridge.flush(keepingDisplayedImage: true)
                if suspendedGeometry == nil, let geometry {
                    geometryChangeHandler?(geometry)
                }
            }
            return .accepted
        case let .configured(epoch, geometry, displayTargetGeneration):
            // Geometry must become visible before the first AppKit display target can exist.
            // The new target will then request its own configuration + IDR generation.
            updateGeometry(geometry, epoch: epoch)
            guard displayBridge.acceptConfiguration(
                for: displayTargetGeneration,
                epoch: epoch
            ) else {
                state = ScreenStreamLifecycleReducer.reduce(state, .configured(epoch: epoch))
                return .accepted
            }
            state = ScreenStreamLifecycleReducer.reduce(state, .configured(epoch: epoch))
            return .accepted
        case let .ready(epoch, geometry, displayTargetGeneration):
            updateGeometry(geometry, epoch: epoch)
            guard displayBridge.isCurrentTarget(generation: displayTargetGeneration) else {
                return .accepted
            }
            state = ScreenStreamLifecycleReducer.reduce(
                state,
                .ready(epoch: epoch, geometry: geometry)
            )
            // Observation reports every assignment: only the change redraws the canvas.
            if isPausedForVisibility { isPausedForVisibility = false }
            if let origin = firstFrameOrigin {
                firstFrameOrigin = nil
                let elapsedMs = Int(origin.duration(to: .now) / .milliseconds(1))
                MirrorLog.stream.info(
                    "Stream first frame device=\(self.deviceID, privacy: .id) elapsedMs=\(elapsedMs, privacy: .public)"
                )
            }
            return .accepted
        case let .sample(sample, displayTargetGeneration):
            // Samples after a held geometry belong to its epoch.
            decodedFrameGeometry = pendingGeometry?.geometry ?? geometry
            let outcome = displayBridge.enqueue(
                sample,
                generation: displayTargetGeneration
            )
            recordCadence(accepted: outcome == .accepted)
            // The first frame of a new epoch the layer took: its geometry goes out in the same
            // main-actor turn, so the layer's size and turn change with the picture they
            // describe. A frame the layer refused leaves the last picture and its geometry; with
            // no synchronized layer (the 3D mirror draws instead) there is no picture to keep in
            // step, so the epoch's geometry goes out with its frame all the same.
            if outcome == .accepted {
                if displayBridge.needsEpochPicture, let epochGeometry = pendingGeometry?.geometry ?? geometry {
                    displayBridge.presentEpoch(epochGeometry, image: sample.pixelBuffer)
                }
                presentPendingGeometry()
            } else if outcome == .targetUnavailable {
                presentPendingGeometry()
            }
            // The placeholder leaves only once a picture is in the layer, never on the geometry
            // event that precedes it.
            if outcome == .accepted, !hasPresentedFrame {
                hasPresentedFrame = true
            }
            // The decoded picture goes to the 3D mirror whatever the display layer did with it:
            // that layer sits hidden under the 3D view and may not be synchronized yet, and a
            // static screen sends no other frame.
            if let pixelBuffer = sample.pixelBuffer {
                if frameHandler != nil { lastDecodedFrame = pixelBuffer }
                frameHandler?(pixelBuffer)
            }
            return outcome
        case let .companionFrame(sample):
            if let pixelBuffer = sample.pixelBuffer {
                companionFrameHandler?(pixelBuffer)
            }
            return .accepted
        case let .statistics(metrics):
            self.metrics = metrics
            return .accepted
        case let .touch(touch):
            remoteTouches.receive(touch)
            return .accepted
        case let .reconnecting(attempt):
            remoteTouches.clear()
            // The reopened stream configures its epoch again; a geometry held for a frame that
            // never came is not that epoch's.
            pendingGeometry = nil
            displayBridge.flush(keepingDisplayedImage: true)
            state = ScreenStreamLifecycleReducer.reduce(state, .reconnecting(attempt: attempt))
            return .accepted
        case .closed:
            remoteTouches.clear()
            pendingGeometry = nil
            displayBridge.flush(keepingDisplayedImage: true)
            state = ScreenStreamLifecycleReducer.reduce(state, .closed)
            return .accepted
        }
    }

    /// Every 5 s with samples: how many arrived, how many the display took and the longest gap,
    /// so a stutter is measured on the device that shows it.
    private func recordCadence(accepted: Bool) {
        if let report = cadence.record(at: .now, accepted: accepted) {
            MirrorLog.stream.debug(
                "Stream cadence device=\(self.deviceID, privacy: .id) samples=\(report.samples, privacy: .public) accepted=\(report.accepted, privacy: .public) maxGapMs=\(report.maxGapMs, privacy: .public)"
            )
        }
    }

    private func updateGeometry(_ geometry: MirrorStreamGeometry, epoch: UInt64) {
        // The first geometry counts too: a stream that opens turned re-reads the screen and the
        // shell at once, not when input is ready.
        var changed = pendingGeometry.map { $0.geometry != geometry || $0.epoch != epoch }
            ?? (self.geometry != geometry || geometryEpoch != epoch)
        if let suspended = suspendedGeometry {
            suspendedGeometry = nil
            if suspended == geometry { changed = false }
        }
        if Self.holdsGeometryUntilFrame(
            current: self.geometry,
            hasPresentedFrame: hasPresentedFrame,
            currentEpoch: geometryEpoch,
            incomingEpoch: epoch
        ) {
            pendingGeometry = (geometry, epoch)
        } else {
            pendingGeometry = nil
            self.geometry = geometry
            geometryEpoch = epoch
        }
        if changed {
            geometryChangeHandler?(geometry)
        }
    }

    /// A geometry waits for its epoch's first frame only while a picture of another epoch is on
    /// screen. Without a picture (opening, after a flush) it goes out at once: the display target
    /// only exists once there is a geometry to lay it out with.
    public nonisolated static func holdsGeometryUntilFrame(
        current: MirrorStreamGeometry?,
        hasPresentedFrame: Bool,
        currentEpoch: UInt64?,
        incomingEpoch: UInt64
    ) -> Bool {
        current != nil && hasPresentedFrame && currentEpoch != incomingEpoch
    }

    private func presentPendingGeometry() {
        guard let pending = pendingGeometry else { return }
        pendingGeometry = nil
        geometry = pending.geometry
        geometryEpoch = pending.epoch
    }

    private func displayTargetChanged(generation: UInt64) {
        if task != nil, state.acceptsInput {
            state = .waitingForKeyframe
        }
        Task { [weak self] in
            await self?.pipeline.displayTargetChanged(generation: generation)
        }
    }

    private func recoverDaemon(after error: any Error) async throws {
        guard Self.shouldRecoverDaemon(after: error) else { throw error }
        try await host.ensureDaemon()
        try Task.checkCancellation()
    }

    private static func shouldRecoverDaemon(after error: any Error) -> Bool {
        guard let error = error as? TrailClientError, error.retryable else { return false }
        switch error.code {
        case .daemonUnavailable, .hostTransportUnavailable, .timeout, .deviceNotReady,
             .sessionStale:
            return true
        default:
            return false
        }
    }
}

/// Counts samples over a window: the cadence a stream reaches the display at.
struct SampleCadence {
    struct Report {
        let samples: Int
        let accepted: Int
        let maxGapMs: Int
    }

    static let window: Duration = .seconds(5)
    private var start: ContinuousClock.Instant?
    private var last: ContinuousClock.Instant?
    private var samples = 0
    private var accepted = 0
    private var maxGap: Duration = .zero

    /// Records one sample; returns the window's report once it has lasted `window`.
    mutating func record(at now: ContinuousClock.Instant, accepted wasAccepted: Bool) -> Report? {
        // A still screen sends nothing: a pause longer than 2 s is idle, not a stutter.
        if let last, last.duration(to: now) < .seconds(2) { maxGap = max(maxGap, last.duration(to: now)) }
        last = now
        samples += 1
        if wasAccepted { accepted += 1 }
        guard let start else {
            start = now
            return nil
        }
        guard start.duration(to: now) >= Self.window else { return nil }
        let report = Report(samples: samples, accepted: accepted, maxGapMs: Int(maxGap / .milliseconds(1)))
        self = SampleCadence()
        self.start = now
        self.last = now
        return report
    }
}
