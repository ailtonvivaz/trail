import Foundation
import Synchronization
import TrailScreenRecording
import TrailRuntime

protocol IOSSimulatorStreamHubbing: Sendable {
    func openScreenStream(
        geometry: ScreenGeometry
    ) throws -> any PlatformScreenStreamSubscription
    func openVisualObservation(
        geometry: ScreenGeometry
    ) throws -> any PlatformVisualObservationSubscription
    /// A signal per framebuffer frame (SimulatorKit's damage callback: only when something on
    /// screen was redrawn), nothing encoded. Keeps the source running while the stream is
    /// consumed; it ends when the hub stops.
    func openFrameChanges(geometry: ScreenGeometry) throws -> AsyncStream<Void>
    /// Geometry of the latest framebuffer frame, when the source is running.
    func currentGeometry() -> ScreenGeometry?
    /// Source of truth for the lit panel of a multi-panel device; the hub asks it again when an
    /// unselected panel draws or after an explicit fold change.
    func setDisplayResolver(_ resolver: @escaping @Sendable () async throws -> ScreenGeometry)
    /// Notified when an unselected integrated panel draws a live framebuffer frame, carrying that
    /// panel's framebuffer pixel size so the lit-panel settle machine can switch without waiting
    /// for CoreDevice's lagging `Display.active` report.
    func setUnselectedPanelDrawObserver(_ observer: (@Sendable (ScreenPixelSize) -> Void)?)
    /// Re-resolves the lit panel now (after a fold change the caller performed).
    func invalidateActiveDisplay()
    /// Records every panel into `directory` until the video stops; keeps the source running
    /// without a stream subscriber.
    /// `soundOfUDID`: the simulator whose sound the video records (nil = no sound).
    func openClip(
        geometry: ScreenGeometry,
        directory: URL,
        soundOfUDID: String?
    ) throws -> any PlatformScreenVideoRecording
    /// A foldable's hinge reading, for the videos recording now.
    func recordHinge(degrees: Double)
    func requestRecordingFrame()
    func shutdown()
}

extension IOSSimulatorStreamHubbing {
    func openFrameChanges(geometry _: ScreenGeometry) throws -> AsyncStream<Void> {
        throw TrailError(code: .capabilityUnavailable, message: "This screen source does not signal frames.")
    }

    func setDisplayResolver(_ resolver: @escaping @Sendable () async throws -> ScreenGeometry) {}
    func setUnselectedPanelDrawObserver(_ observer: (@Sendable (ScreenPixelSize) -> Void)?) {}
    func invalidateActiveDisplay() {}
    func recordHinge(degrees: Double) {}
    func requestRecordingFrame() {}
    func openClip(
        geometry: ScreenGeometry,
        directory: URL,
        soundOfUDID: String?
    ) throws -> any PlatformScreenVideoRecording {
        throw TrailError(
            code: .capabilityUnavailable,
            message: "This screen source cannot record a video.",
            details: [.init(key: "capability", value: "screenVideo")]
        )
    }
}

protocol IOSSimulatorH264EncoderFactory: Sendable {
    /// `width`×`height` is the source framebuffer; the encoder turns each frame clockwise by
    /// `quarterTurns` before encoding.
    func makeEncoder(
        mediaQueue: DispatchQueue,
        width: Int,
        height: Int,
        quarterTurns: Int,
        metricsRecorder: ScreenStreamProducerMetricsRecorder,
        clock: any RuntimeClock
    ) throws -> any IOSSimulatorH264Encoding
}

struct DefaultIOSSimulatorH264EncoderFactory: IOSSimulatorH264EncoderFactory {
    func makeEncoder(
        mediaQueue: DispatchQueue,
        width: Int,
        height: Int,
        quarterTurns: Int,
        metricsRecorder: ScreenStreamProducerMetricsRecorder,
        clock: any RuntimeClock
    ) throws -> any IOSSimulatorH264Encoding {
        try IOSSimulatorH264Encoder(
            mediaQueue: mediaQueue,
            width: width,
            height: height,
            quarterTurns: quarterTurns,
            metricsRecorder: metricsRecorder,
            clock: clock
        )
    }
}

/// Owns the single framebuffer source and H.264 encoder for one Session generation.
/// All media work is serialized on `mediaQueue`; the mutex only protects short state handoffs.
final class IOSSimulatorStreamHub: IOSSimulatorStreamHubbing, Sendable {
    private typealias VisualWaiter = VisualSampleWait

    struct MetricsDiagnostics: Sendable {
        let producer: ScreenStreamProducerStatistics
        let subscribers: [BoundedScreenStreamMailbox.MetricsDiagnostics]
    }

    private struct VisualOwner {
        var minimumSequence: UInt64
        var waiter: VisualWaiter?
    }

    private struct PendingFrame {
        let frame: IOSSimulatorFramebuffer
        let geometry: ScreenGeometry
        /// Clockwise quarter turns that bring this frame upright before it is encoded.
        let quarterTurns: Int
        let epoch: ScreenStreamEpoch
        let sequence: UInt64
    }

    private struct FrameContext {
        let pendingFrame: PendingFrame
        let needsVisualSample: Bool
        let mailboxesToResynchronize: [BoundedScreenStreamMailbox]
        let geometryChanged: Bool
        let videoRecorders: [IOSSimulatorVideoRecorder]
    }

    /// A private read can only extend the panel the recorder is already receiving.
    /// A new public frame supersedes a queued request, even within the same epoch.
    struct RecordingTarget: Equatable, Sendable {
        let recorderID: UUID
        let sequence: UInt64
        let descriptor: IOSSimulatorFramebufferDescriptor
        let width: Int
        let height: Int

        func accepts(_ frame: IOSSimulatorFramebuffer, requestedAt: UInt64, current: Self?) -> Bool {
            current == self && frame.descriptor == descriptor && frame.width == width && frame.height == height
                && frame.capturedAtMonotonicNanoseconds >= requestedAt
        }
    }

    private struct State {
        var displayResolver: (@Sendable () async throws -> ScreenGeometry)?
        var unselectedPanelDrawObserver: (@Sendable (ScreenPixelSize) -> Void)?
        var lastUnselectedDrawNotifiedSize: ScreenPixelSize?
        var lastUnselectedDrawNotifiedAt: UInt64?
        var displayResolutionInFlight = false
        var displayResolutionPending = false
        var lastDisplayResolutionAt: UInt64?
        var stopped = false
        var terminalError: TrailError?
        var sourceRunning = false
        var declaredGeometry: ScreenGeometry?
        var currentGeometry: ScreenGeometry?
        var width: Int?
        var height: Int?
        var quarterTurns = 0
        var epochRawValue: UInt64 = 0
        var frameSequence: UInt64 = 0
        var encodedChunkSequence: UInt64 = 0
        var videoMailboxes: [UUID: BoundedScreenStreamMailbox] = [:]
        var visualOwners: [UUID: VisualOwner] = [:]
        var frameListeners: [UUID: AsyncStream<Void>.Continuation] = [:]
        var videoRecorders: [UUID: IOSSimulatorVideoRecorder] = [:]
        var recordingTarget: RecordingTarget?
        var latestVisualSample: PlatformVisualSample?
        var latestConfiguration: EncodedScreenChunk?
        var encoder: (any IOSSimulatorH264Encoding)?
        var encoderGeneration: UInt64 = 0
        var inFlightEncoderGeneration: UInt64?
        var pendingFrame: PendingFrame?
        var forceKeyframe = true
        /// One bounded follow-up IDR is required after a requested synchronization point so
        /// single-frame hardware decoders can emit while the screen is otherwise completely idle.
        var forceKeyframeNeedsConfirmation = true
        var keyframeCaptureRequested = false
        var encodedFrameCount: UInt64 = 0
        var lastStatisticsEncodedFrameCount: UInt64 = 0
        var lastStatisticsAtMonotonicNanoseconds: UInt64?
        var emittedInitialStatistics = false
        var selectedNativeSize: ScreenPixelSize?
        /// Watches the running source for a frame silence that is a stall, not a still screen.
        var watchdog: ScreenStreamWatchdog?
    }

    private let mediaQueue: DispatchQueue
    private let source: any IOSSimulatorFramebufferSourcing
    private let encoderFactory: any IOSSimulatorH264EncoderFactory
    private let metricsRecorder: ScreenStreamProducerMetricsRecorder
    private let clock: any RuntimeClock
    private let state = Mutex(State())
    private let companion: IOSSimulatorCompanionTrack

    convenience init(deviceUDID: String) {
        let queue = DispatchQueue(
            label: "dev.trail.ios-simulator.stream.\(deviceUDID)",
            qos: .userInteractive
        )
        let metricsRecorder = ScreenStreamProducerMetricsRecorder()
        let clock = ContinuousRuntimeClock()
        self.init(
            mediaQueue: queue,
            source: IOSSimulatorFramebufferSource(
                deviceUDID: deviceUDID,
                callbackQueue: queue,
                backend: SimulatorKitFramebufferBackend(
                    clock: clock,
                    metricsRecorder: metricsRecorder
                )
            ),
            encoderFactory: DefaultIOSSimulatorH264EncoderFactory(),
            metricsRecorder: metricsRecorder,
            clock: clock
        )
    }

    init(
        mediaQueue: DispatchQueue,
        source: any IOSSimulatorFramebufferSourcing,
        encoderFactory: any IOSSimulatorH264EncoderFactory,
        metricsRecorder: ScreenStreamProducerMetricsRecorder = .init(),
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.mediaQueue = mediaQueue
        self.source = source
        self.encoderFactory = encoderFactory
        self.metricsRecorder = metricsRecorder
        self.clock = clock
        self.companion = IOSSimulatorCompanionTrack(
            mediaQueue: mediaQueue,
            encoderFactory: encoderFactory,
            clock: clock
        )
        companion.attach { [weak self] in
            self?.state.withLock { Array($0.videoMailboxes.values) } ?? []
        }
    }

    var pendingVisualWaitCount: Int {
        state.withLock { $0.visualOwners.values.count(where: { $0.waiter != nil }) }
    }

    func metricsDiagnostics() -> MetricsDiagnostics {
        let context = state.withLock { state in
            (state.epochRawValue, Array(state.videoMailboxes.values))
        }
        let epoch = try! ScreenStreamEpoch(rawValue: max(1, context.0))
        return MetricsDiagnostics(
            producer: metricsRecorder.snapshot(epoch: epoch),
            subscribers: context.1.map { $0.metricsDiagnostics() }
        )
    }

    func statisticsSnapshots() -> [ScreenStreamStatistics] {
        let sampledAt = clock.now()
        let context = state.withLock { state in
            (state.epochRawValue, Array(state.videoMailboxes.values))
        }
        guard context.0 > 0,
              let epoch = try? ScreenStreamEpoch(rawValue: context.0)
        else { return [] }
        let producer = metricsRecorder.snapshot(epoch: epoch)
        return context.1.map { mailbox in
            ScreenStreamStatistics(
                sampledAtMonotonicNanoseconds: sampledAt,
                epoch: epoch,
                producer: producer,
                subscriber: mailbox.statisticsSnapshot()
            )
        }
    }

    func openScreenStream(
        geometry: ScreenGeometry
    ) throws -> any PlatformScreenStreamSubscription {
        try mediaQueue.sync {
            try requireOpen()
            let identifier = UUID()
            let cachedConfiguration = state.withLock { state -> EncodedScreenChunk? in
                state.declaredGeometry = geometry
                return state.latestConfiguration
            }
            applyDisplaySelection(geometry)
            let mailbox = BoundedScreenStreamMailbox(
                cachedConfiguration: cachedConfiguration,
                clock: clock,
                onKeyframeRequest: { [weak self] in self?.requestKeyframe() },
                onCompanionKeyframeRequest: { [weak self] in
                    guard let self else { return }
                    self.mediaQueue.async { self.companion.requestKeyframe() }
                }
            )
            let subscriberCount = state.withLock { state -> Int in
                state.videoMailboxes[identifier] = mailbox
                return state.videoMailboxes.count
            }
            metricsRecorder.setActiveSubscriberCount(subscriberCount)
            do {
                try ensureSourceRunning()
            } catch {
                let terminal = Self.trailError(
                    error,
                    message: "The iOS Simulator screen source could not be started."
                )
                finishOnMediaQueue(throwing: terminal)
                throw terminal
            }
            mailbox.requestKeyframe()
            return HubScreenStreamSubscription(
                mailbox: mailbox,
                onCancel: { [weak self] in self?.removeVideoSubscriber(identifier) }
            )
        }
    }

    func openVisualObservation(
        geometry: ScreenGeometry
    ) throws -> any PlatformVisualObservationSubscription {
        try mediaQueue.sync {
            try requireOpen()
            let identifier = UUID()
            state.withLock { state in
                state.declaredGeometry = geometry
                state.visualOwners[identifier] = VisualOwner(
                    minimumSequence: state.frameSequence &+ 1
                )
            }
            applyDisplaySelection(geometry)
            do {
                try ensureSourceRunning()
            } catch {
                let terminal = Self.trailError(
                    error,
                    message: "The iOS Simulator visual source could not be started."
                )
                finishOnMediaQueue(throwing: terminal)
                throw terminal
            }
            source.requestCurrentFrame()
            return HubVisualObservationSubscription(
                latest: { [weak self] in
                    guard let self else {
                        throw TrailError(code: .cancelled, message: "Visual observation is closed.")
                    }
                    return try await self.latestVisualSample(for: identifier)
                },
                onCancel: { [weak self] in self?.removeVisualSubscriber(identifier) }
            )
        }
    }

    func openFrameChanges(geometry: ScreenGeometry) throws -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let identifier = UUID()
        try mediaQueue.sync {
            try requireOpen()
            state.withLock { state in
                state.declaredGeometry = state.declaredGeometry ?? geometry
                state.frameListeners[identifier] = continuation
            }
            applyDisplaySelection(state.withLock { $0.declaredGeometry } ?? geometry)
            do {
                try ensureSourceRunning()
            } catch {
                state.withLock { _ = $0.frameListeners.removeValue(forKey: identifier) }
                stopSourceIfIdle()
                throw Self.trailError(error, message: "The iOS Simulator frame source could not be started.")
            }
        }
        continuation.onTermination = { [weak self] _ in self?.removeFrameListener(identifier) }
        return stream
    }

    private func removeFrameListener(_ identifier: UUID) {
        mediaQueue.async { [weak self] in
            guard let self else { return }
            self.state.withLock { _ = $0.frameListeners.removeValue(forKey: identifier) }
            self.stopSourceIfIdle()
        }
    }

    func openClip(
        geometry: ScreenGeometry,
        directory: URL,
        soundOfUDID: String?
    ) throws -> any PlatformScreenVideoRecording {
        try mediaQueue.sync {
            try requireOpen()
            let identifier = UUID()
            // Zero is now: the picture on screen is asked for right after, so the video opens on it.
            let timeline = try ScreenVideoTimeline(
                url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
                startedAtMonotonicNanoseconds: clock.now()
            )
            let audio = soundOfUDID.map { _ in
                (
                    sink: ScreenAudioWriter(directory: directory, timeline: timeline, clock: clock),
                    tap: IOSSimulatorAudioTap()
                )
            }
            let recorder = IOSSimulatorVideoRecorder(
                directory: directory,
                timeline: timeline,
                mediaQueue: mediaQueue,
                audio: audio,
                detach: { [weak self] in self?.removeVideoRecorder(identifier) }
            )
            state.withLock { state in
                state.declaredGeometry = state.declaredGeometry ?? geometry
                state.videoRecorders[identifier] = recorder
            }
            applyDisplaySelection(state.withLock { $0.declaredGeometry } ?? geometry)
            do {
                try ensureSourceRunning()
            } catch {
                state.withLock { _ = $0.videoRecorders.removeValue(forKey: identifier) }
                timeline.close()
                throw Self.trailError(error, message: "The iOS Simulator screen source could not be started.")
            }
            // The video opens on the picture already on screen.
            source.requestCurrentFrame()
            if let soundOfUDID { recorder.startAudio(udid: soundOfUDID) }
            IOSSimulatorLog.runtime.debug("Video recorder attached")
            return recorder
        }
    }

    func recordHinge(degrees: Double) {
        let at = clock.now()
        for recorder in state.withLock({ Array($0.videoRecorders.values) }) {
            recorder.record(hingeAngleDegrees: degrees, atMonotonicNanoseconds: at)
        }
    }

    func requestRecordingFrame() {
        // A busy producer can skip this optional read without holding the Session.
        guard let pending = state.withLockIfAvailable({ $0.recordingTarget }), let target = pending else { return }
        let requestedAt = clock.now()
        mediaQueue.async { [weak self] in
            guard let self, self.state.withLock({ $0.recordingTarget == target }),
                  let frame = self.source.currentRecordingFrame() else { return }
            let recorder = self.state.withLock { state -> IOSSimulatorVideoRecorder? in
                guard target.accepts(frame, requestedAt: requestedAt, current: state.recordingTarget) else { return nil }
                return state.videoRecorders[target.recorderID]
            }
            // This read reports no damage. Keep it out of visual observations,
            // the stall watchdog, frame listeners and the mirror encoder.
            recorder?.record(frame)
        }
    }

    private func removeVideoRecorder(_ identifier: UUID) {
        mediaQueue.async { [weak self] in
            guard let self else { return }
            self.state.withLock {
                $0.videoRecorders.removeValue(forKey: identifier)
                if $0.recordingTarget?.recorderID == identifier { $0.recordingTarget = nil }
            }
            self.stopSourceIfIdle()
        }
    }

    func currentGeometry() -> ScreenGeometry? {
        state.withLock { state in
            state.sourceRunning ? state.currentGeometry : nil
        }
    }

    func setDisplayResolver(_ resolver: @escaping @Sendable () async throws -> ScreenGeometry) {
        state.withLock { $0.displayResolver = resolver }
    }

    func setUnselectedPanelDrawObserver(_ observer: (@Sendable (ScreenPixelSize) -> Void)?) {
        state.withLock { state in
            state.unselectedPanelDrawObserver = observer
            state.lastUnselectedDrawNotifiedSize = nil
            state.lastUnselectedDrawNotifiedAt = nil
        }
    }

    func invalidateActiveDisplay() {
        requestDisplayResolution(force: true)
    }

    /// Minimum spacing between lit-panel resolutions triggered by unselected-panel damage. A fold
    /// animates the newly lit panel for longer than this, so a resolution that ran before
    /// SpringBoard switched is followed by another one.
    static let displayResolutionIntervalNanoseconds: UInt64 = 400_000_000
    /// Minimum spacing between repeated unselected-panel draw notifications for the same size; the
    /// first frame of a panel notifies immediately.
    static let unselectedPanelDrawNotifyIntervalNanoseconds: UInt64 = 250_000_000

    private func notifyUnselectedPanelDraw(_ frame: IOSSimulatorFramebuffer) {
        let size: ScreenPixelSize
        do {
            size = try ScreenPixelSize(width: frame.width, height: frame.height)
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Unselected panel draw not reported; frame size invalid width=\(frame.width, privacy: .public) height=\(frame.height, privacy: .public) code=\(error: error)"
            )
            return
        }
        let now = clock.now()
        let observer = state.withLock { state -> (@Sendable (ScreenPixelSize) -> Void)? in
            guard !state.stopped, let observer = state.unselectedPanelDrawObserver else { return nil }
            if state.lastUnselectedDrawNotifiedSize == size,
               let last = state.lastUnselectedDrawNotifiedAt,
               now &- last < Self.unselectedPanelDrawNotifyIntervalNanoseconds
            {
                return nil
            }
            state.lastUnselectedDrawNotifiedSize = size
            state.lastUnselectedDrawNotifiedAt = now
            return observer
        }
        observer?(size)
    }

    private func applyDisplaySelection(_ geometry: ScreenGeometry) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let previous = state.withLock {
            $0.recordingTarget = nil
            return $0.selectedNativeSize
        }
        guard let display = geometry.display, display.isFoldable else {
            state.withLock { $0.selectedNativeSize = nil }
            source.observeUnselectedFrames(nil)
            companion.reset()
            source.select(nativePixelSize: nil, onUnselectedDamage: nil)
            return
        }
        state.withLock { $0.selectedNativeSize = display.nativePixelSize }
        // The panel that was the companion is the lit one now: the other one starts its own.
        if previous != display.nativePixelSize {
            companion.reset()
            state.withLock {
                $0.lastUnselectedDrawNotifiedSize = nil
                $0.lastUnselectedDrawNotifiedAt = nil
            }
        }
        source.observeUnselectedFrames { [weak self] frame in
            guard let self else { return }
            self.notifyUnselectedPanelDraw(frame)
            self.companion.handle(frame)
            // The panel going dark is part of the video too (both draw for about a second).
            for recorder in self.state.withLock({ Array($0.videoRecorders.values) }) {
                recorder.record(frame)
            }
        }
        source.select(
            nativePixelSize: display.nativePixelSize,
            onUnselectedDamage: { [weak self] in self?.requestDisplayResolution(force: false) }
        )
    }

    private func requestDisplayResolution(force: Bool) {
        let now = clock.now()
        let resolver = state.withLock { state -> (@Sendable () async throws -> ScreenGeometry)? in
            // Panel damage re-resolves a foldable's lit panel; a forced resolution (a turn) runs
            // for any device, so a turned single display streams upright too.
            guard !state.stopped, let resolver = state.displayResolver,
                  force || state.declaredGeometry?.display?.isFoldable == true
            else { return nil }
            if state.displayResolutionInFlight {
                state.displayResolutionPending = true
                return nil
            }
            if !force, let last = state.lastDisplayResolutionAt,
               now &- last < Self.displayResolutionIntervalNanoseconds
            {
                return nil
            }
            state.displayResolutionInFlight = true
            state.recordingTarget = nil
            state.lastDisplayResolutionAt = now
            return resolver
        }
        guard let resolver else { return }
        Task { [weak self] in
            let resolved: ScreenGeometry?
            do {
                resolved = try await resolver()
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Lit-panel resolution for the screen stream failed: \(error: error)"
                )
                resolved = nil
            }
            guard let self else { return }
            self.mediaQueue.async {
                let again = self.state.withLock { state -> Bool in
                    state.displayResolutionInFlight = false
                    if let resolved, !state.stopped { state.declaredGeometry = resolved }
                    defer { state.displayResolutionPending = false }
                    return state.displayResolutionPending
                }
                if let resolved {
                    self.applyDisplaySelection(resolved)
                    // A turned single display may not draw again for a while: the frame on
                    // screen is sent again under the resolved geometry, so the stream turns at once.
                    if resolved.display?.isFoldable != true { self.source.requestCurrentFrame() }
                }
                if again { self.requestDisplayResolution(force: false) }
            }
        }
    }

    func shutdown() {
        mediaQueue.sync {
            finishOnMediaQueue(throwing: nil)
        }
    }

    private func requireOpen() throws {
        try state.withLock { state in
            guard !state.stopped else {
                throw state.terminalError ?? TrailError(
                    code: .cancelled,
                    message: "The iOS Simulator stream hub is closed."
                )
            }
        }
    }

    private func ensureSourceRunning() throws {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let shouldStart = state.withLock { state -> Bool in
            guard !state.sourceRunning else { return false }
            state.recordingTarget = nil
            state.sourceRunning = true
            return true
        }
        guard shouldStart else { return }
        do {
            try source.start(
                onFrame: { [weak self] frame in self?.handle(frame) },
                onTerminal: { [weak self] error in self?.handleSourceTerminal(error) }
            )
            metricsRecorder.setActiveSource(true)
            startWatchdog()
        } catch {
            state.withLock { $0.sourceRunning = false }
            metricsRecorder.setActiveSource(false)
            throw error
        }
    }

    /// Frame-silence watchdog. A still screen sends no frames, so after a silence the probe
    /// re-reads the live framebuffer: the encoder then says whether the picture differs from the
    /// last one sent (`unchanged` = a still screen) or the source says nothing at all. A different
    /// picture, or no answer, restarts the source in place (`restartSource`).
    private func startWatchdog() {
        let watchdog = ScreenStreamWatchdog(
            timing: .iosSimulator,
            clock: clock,
            probe: { [weak self] in
                self?.source.requestCurrentFrame()
                return nil
            },
            restart: { [weak self] reason in self?.restartSource(reason: reason) }
        )
        let replaced = state.withLock { state -> ScreenStreamWatchdog? in
            defer { state.watchdog = watchdog }
            return state.watchdog
        }
        replaced?.stop()
        watchdog.start()
    }

    private func noteWatchdogFrame(_ evidence: ScreenStreamStallPolicy.FrameEvidence) {
        state.withLock { $0.watchdog }?.noteFrame(evidence)
    }

    private func restartSource(reason: ScreenStreamStallPolicy.Reason) {
        mediaQueue.async { [weak self] in
            guard let self else { return }
            let context = self.state.withLock { state -> (
                ScreenStreamWatchdog?, ScreenGeometry?
            )? in
                guard !state.stopped, state.sourceRunning else { return nil }
                state.sourceRunning = false
                state.forceKeyframe = true
                state.forceKeyframeNeedsConfirmation = true
                state.keyframeCaptureRequested = false
                defer { state.watchdog = nil }
                return (state.watchdog, state.declaredGeometry)
            }
            guard let context else { return }
            IOSSimulatorLog.runtime.debug(
                "Screen source restarting after a stall reason=\(reason, privacy: .public)"
            )
            context.0?.stop()
            self.source.stop()
            self.metricsRecorder.setActiveSource(false)
            if let geometry = context.1 { self.applyDisplaySelection(geometry) }
            do {
                try self.ensureSourceRunning()
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "Screen source restart failed; ending the stream for a client reconnect reason=\(reason, privacy: .public) code=\(error: error)"
                )
                self.finishOnMediaQueue(throwing: Self.trailError(
                    error,
                    message: "The iOS Simulator screen source could not be restarted after a stall."
                ))
            }
        }
    }

    private func handle(_ frame: IOSSimulatorFramebuffer) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        guard frame.width > 0, frame.height > 0 else {
            finishOnMediaQueue(throwing: TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator emitted an invalid framebuffer size."
            ))
            return
        }

        let context: FrameContext
        do {
            context = try state.withLock { state in
                guard !state.stopped, let declared = state.declaredGeometry else {
                    throw TrailError(
                        code: .cancelled,
                        message: "The iOS Simulator stream hub has no active geometry."
                    )
                }
                let geometry = try Self.geometry(for: frame, declared: declared)
                let quarterTurns = IOSSimulatorScreenshotPNGEncoder.uprightQuarterTurns(
                    for: frame,
                    seed: declared
                )
                state.keyframeCaptureRequested = false
                let geometryChanged = state.currentGeometry != geometry
                    || state.quarterTurns != quarterTurns
                var mailboxesToResynchronize: [BoundedScreenStreamMailbox] = []
                if geometryChanged {
                    IOSSimulatorLog.runtime.debug(
                        "Stream geometry changed frame=\(frame.width, privacy: .public)x\(frame.height, privacy: .public) upright=\(declared.pixelSize.map { "\($0.width)x\($0.height)" } ?? "none", privacy: .private) contentRotation=\(declared.display?.contentRotation ?? -1, privacy: .public) quarterTurns=\(quarterTurns, privacy: .public)"
                    )
                    guard state.epochRawValue < UInt64.max else {
                        throw TrailError(
                            code: .hostTransportUnavailable,
                            message: "The iOS Simulator stream epoch exhausted its sequence space."
                        )
                    }
                    state.epochRawValue += 1
                    state.width = frame.width
                    state.height = frame.height
                    state.quarterTurns = quarterTurns
                    state.currentGeometry = geometry
                    state.latestConfiguration = nil
                    state.encodedChunkSequence = 0
                    state.encodedFrameCount = 0
                    state.lastStatisticsEncodedFrameCount = 0
                    state.lastStatisticsAtMonotonicNanoseconds = nil
                    state.emittedInitialStatistics = false
                    state.forceKeyframe = true
                    state.forceKeyframeNeedsConfirmation = true
                    state.encoderGeneration &+= 1
                    state.encoder?.invalidate()
                    state.encoder = nil
                    mailboxesToResynchronize = Array(state.videoMailboxes.values)
                } else {
                    state.currentGeometry = geometry
                }
                guard state.frameSequence < UInt64.max else {
                    throw TrailError(
                        code: .hostTransportUnavailable,
                        message: "The iOS Simulator frame sequence exhausted its sequence space."
                    )
                }
                state.frameSequence += 1
                let epoch = try ScreenStreamEpoch(rawValue: state.epochRawValue)
                state.recordingTarget = nil
                if state.videoRecorders.count == 1, let id = state.videoRecorders.keys.first,
                   !state.displayResolutionInFlight, !state.displayResolutionPending,
                   state.selectedNativeSize == nil, geometry.display?.isFoldable != true {
                    state.recordingTarget = RecordingTarget(
                        recorderID: id, sequence: state.frameSequence, descriptor: frame.descriptor,
                        width: frame.width, height: frame.height
                    )
                }
                return FrameContext(
                    pendingFrame: PendingFrame(
                        frame: frame,
                        geometry: geometry,
                        quarterTurns: quarterTurns,
                        epoch: epoch,
                        sequence: state.frameSequence
                    ),
                    needsVisualSample: !state.visualOwners.isEmpty,
                    mailboxesToResynchronize: mailboxesToResynchronize,
                    geometryChanged: geometryChanged,
                    videoRecorders: Array(state.videoRecorders.values)
                )
            }
        } catch let error as TrailError {
            if error.code != .cancelled { finishOnMediaQueue(throwing: error) }
            return
        } catch {
            finishOnMediaQueue(throwing: Self.trailError(
                error,
                message: "The iOS Simulator framebuffer geometry could not be resolved."
            ))
            return
        }

        metricsRecorder.beginEpoch(context.pendingFrame.epoch)
        metricsRecorder.recordCapturedFrame(epoch: context.pendingFrame.epoch)
        if context.geometryChanged {
            metricsRecorder.setActiveEncoder(false)
        }

        for mailbox in context.mailboxesToResynchronize {
            mailbox.awaitNextSynchronizationPoint()
        }

        for listener in state.withLock({ Array($0.frameListeners.values) }) {
            listener.yield()
        }

        if context.needsVisualSample {
            do {
                let sample = try IOSSimulatorVisualSampler.sample(
                    frame: frame,
                    geometry: context.pendingFrame.geometry,
                    epoch: context.pendingFrame.epoch,
                    sequence: context.pendingFrame.sequence
                )
                publish(sample)
            } catch let error as TrailError {
                finishOnMediaQueue(throwing: error)
                return
            } catch {
                finishOnMediaQueue(throwing: Self.trailError(
                    error,
                    message: "The iOS Simulator visual sample could not be produced."
                ))
                return
            }
        }

        for recorder in context.videoRecorders {
            recorder.record(frame)
            recorder.record(
                context.pendingFrame.geometry,
                uprightQuarterTurns: context.pendingFrame.quarterTurns,
                atMonotonicNanoseconds: frame.capturedAtMonotonicNanoseconds
            )
        }

        admitForEncoding(context.pendingFrame)
    }

    private func admitForEncoding(_ frame: PendingFrame) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let admission = state.withLock { state -> (shouldBegin: Bool, replacedPending: Bool)? in
            guard !state.stopped, !state.videoMailboxes.isEmpty else { return nil }
            if state.inFlightEncoderGeneration != nil {
                let replacedPending = state.pendingFrame != nil
                state.pendingFrame = frame
                return (false, replacedPending)
            }
            state.pendingFrame = nil
            return (true, false)
        }
        guard let admission else {
            // Nothing is encoded (no video subscriber): the frame still proves the source lives.
            noteWatchdogFrame(.liveness)
            metricsRecorder.setPendingFrame(false)
            return
        }
        if !admission.shouldBegin {
            metricsRecorder.recordCoalescedFrame(
                epoch: frame.epoch,
                replacedPendingFrame: admission.replacedPending
            )
            metricsRecorder.setPendingFrame(true)
            return
        }
        metricsRecorder.setPendingFrame(false)
        beginEncoding(frame)
    }

    private func beginEncoding(_ frame: PendingFrame) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let encoder: any IOSSimulatorH264Encoding
        do {
            if let existing = state.withLock({ $0.encoder }) {
                encoder = existing
            } else {
                let created = try encoderFactory.makeEncoder(
                    mediaQueue: mediaQueue,
                    width: frame.frame.width,
                    height: frame.frame.height,
                    quarterTurns: frame.quarterTurns,
                    metricsRecorder: metricsRecorder,
                    clock: clock
                )
                state.withLock { state in
                    state.encoderGeneration &+= 1
                    state.encoder = created
                }
                metricsRecorder.setActiveEncoder(true)
                encoder = created
            }
        } catch {
            finishOnMediaQueue(throwing: Self.trailError(
                error,
                message: "The iOS Simulator H.264 encoder could not be created."
            ))
            return
        }

        let admission = state.withLock { state -> (UInt64, Bool, Bool)? in
            guard !state.stopped, !state.videoMailboxes.isEmpty else { return nil }
            let generation = state.encoderGeneration
            state.inFlightEncoderGeneration = generation
            let forceKeyframe = state.forceKeyframe
            let needsConfirmation = forceKeyframe && state.forceKeyframeNeedsConfirmation
            state.forceKeyframe = false
            state.forceKeyframeNeedsConfirmation = false
            return (generation, forceKeyframe, needsConfirmation)
        }
        guard let admission else { return }
        metricsRecorder.setEncodeInFlight(true)
        let encodeStartedAt = clock.now()
        if encodeStartedAt >= frame.frame.capturedAtMonotonicNanoseconds {
            metricsRecorder.recordCaptureToEncodeStart(
                epoch: frame.epoch,
                durationNanoseconds:
                    encodeStartedAt - frame.frame.capturedAtMonotonicNanoseconds
            )
        }
        encoder.encode(
            frame: frame.frame,
            geometry: frame.geometry,
            epoch: frame.epoch,
            sequence: frame.sequence,
            forceKeyframe: admission.1
        ) { [weak self] result in
            self?.finishEncoding(
                result,
                generation: admission.0,
                requestConfirmationKeyframe: admission.2
            )
        }
    }

    private func finishEncoding(
        _ result: Result<IOSSimulatorH264EncodingOutcome, TrailError>,
        generation: UInt64,
        requestConfirmationKeyframe: Bool
    ) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let disposition = state.withLock { state -> (Bool, PendingFrame?)? in
            guard state.inFlightEncoderGeneration == generation else { return nil }
            state.inFlightEncoderGeneration = nil
            let deliver = !state.stopped
                && state.encoderGeneration == generation
                && !state.videoMailboxes.isEmpty
            let pending = state.pendingFrame
            state.pendingFrame = nil
            return (deliver, pending)
        }
        guard let disposition else { return }
        metricsRecorder.setEncodeInFlight(false)
        metricsRecorder.setPendingFrame(false)

        var publishedKeyframe = false
        if disposition.0 {
            switch result {
            case let .failure(error):
                finishOnMediaQueue(throwing: error)
                return
            case .success(.dropped):
                noteWatchdogFrame(.liveness)
            case .success(.unchanged):
                noteWatchdogFrame(.liveness)
            case let .success(.encoded(frame)):
                do {
                    try publish(frame)
                    publishedKeyframe = frame.isKeyframe
                    // A keyframe may only repeat the picture for a new decoder; a delta is new picture.
                    noteWatchdogFrame(frame.isKeyframe ? .liveness : .picture)
                } catch let error as TrailError {
                    finishOnMediaQueue(throwing: error)
                    return
                } catch {
                    finishOnMediaQueue(throwing: Self.trailError(
                        error,
                        message: "The encoded iOS Simulator frame could not be published."
                    ))
                    return
                }
            }
        }

        if requestConfirmationKeyframe, publishedKeyframe {
            let shouldRequestCurrentFrame = state.withLock { state -> Bool in
                guard !state.stopped,
                      state.encoderGeneration == generation,
                      !state.videoMailboxes.isEmpty
                else { return false }
                state.forceKeyframe = true
                guard disposition.1 == nil, !state.keyframeCaptureRequested else { return false }
                state.keyframeCaptureRequested = true
                return true
            }
            if shouldRequestCurrentFrame { source.requestCurrentFrame() }
        }

        if let pending = disposition.1 {
            admitForEncoding(pending)
        }
    }

    private func publish(_ frame: IOSSimulatorH264EncodedFrame) throws {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let kind: ScreenStreamChunkKind = frame.isKeyframe ? .keyframe : .delta
        let configurationPayload = state.withLock { state -> Data? in
            if let decoderConfiguration = frame.decoderConfiguration {
                return decoderConfiguration
            }
            guard frame.isKeyframe,
                  state.latestConfiguration?.epoch == frame.epoch
            else { return nil }
            return state.latestConfiguration?.payload
        }
        let requiredSequences: UInt64 = configurationPayload == nil ? 1 : 2
        let firstSequence = try state.withLock { state -> UInt64 in
            guard state.encodedChunkSequence <= UInt64.max - requiredSequences else {
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The encoded screen chunk sequence exhausted its sequence space."
                )
            }
            let first = state.encodedChunkSequence + 1
            state.encodedChunkSequence += requiredSequences
            return first
        }
        let frameSequence = firstSequence + requiredSequences - 1
        let chunk = try EncodedScreenChunk(
            kind: kind,
            codec: .h264,
            format: .avcc,
            epoch: frame.epoch,
            sequence: frameSequence,
            capturedAtMonotonicNanoseconds: frame.capturedAtMonotonicNanoseconds,
            geometry: frame.geometry,
            payload: frame.payload
        )
        let mailboxes = state.withLock { Array($0.videoMailboxes.values) }
        if let configurationPayload {
            let configuration = try EncodedScreenChunk(
                kind: .configuration,
                codec: .h264,
                format: .avcc,
                epoch: frame.epoch,
                sequence: firstSequence,
                capturedAtMonotonicNanoseconds: frame.capturedAtMonotonicNanoseconds,
                geometry: frame.geometry,
                payload: configurationPayload
            )
            state.withLock { $0.latestConfiguration = configuration }
            for mailbox in mailboxes {
                mailbox.offerSynchronizationPoint(
                    configuration: configuration,
                    keyframe: chunk
                )
            }
        } else {
            for mailbox in mailboxes {
                mailbox.offer(.chunk(chunk))
            }
        }

        metricsRecorder.recordEncodedFrame(
            epoch: frame.epoch,
            byteCount: frame.payload.count,
            isKeyframe: frame.isKeyframe
        )

        let sampledAt = clock.now()
        let shouldPublishStatistics = state.withLock { state -> Bool in
            state.encodedFrameCount = ScreenStreamSaturating.increment(state.encodedFrameCount)
            if !state.emittedInitialStatistics {
                guard frame.isKeyframe else { return false }
                state.emittedInitialStatistics = true
                state.lastStatisticsEncodedFrameCount = state.encodedFrameCount
                state.lastStatisticsAtMonotonicNanoseconds = sampledAt
                return true
            }
            guard state.encodedFrameCount - state.lastStatisticsEncodedFrameCount >= 30,
                  let lastSampledAt = state.lastStatisticsAtMonotonicNanoseconds,
                  sampledAt >= lastSampledAt,
                  sampledAt - lastSampledAt >= 500_000_000
            else { return false }
            state.lastStatisticsEncodedFrameCount = state.encodedFrameCount
            state.lastStatisticsAtMonotonicNanoseconds = sampledAt
            return true
        }
        if shouldPublishStatistics {
            offerStatistics(
                sampledAtMonotonicNanoseconds: sampledAt,
                epoch: frame.epoch,
                to: mailboxes
            )
        }
    }

    private func offerStatistics(
        sampledAtMonotonicNanoseconds: UInt64,
        epoch: ScreenStreamEpoch,
        to mailboxes: [BoundedScreenStreamMailbox]
    ) {
        let producer = metricsRecorder.snapshot(epoch: epoch)
        for mailbox in mailboxes {
            mailbox.offer(.statistics(ScreenStreamStatistics(
                sampledAtMonotonicNanoseconds: sampledAtMonotonicNanoseconds,
                epoch: epoch,
                producer: producer,
                subscriber: mailbox.statisticsSnapshot()
            )))
        }
    }

    private func publish(_ sample: PlatformVisualSample) {
        let waiters = state.withLock { state -> [VisualWaiter] in
            guard !state.stopped else { return [] }
            state.latestVisualSample = sample
            var waiters: [VisualWaiter] = []
            for identifier in Array(state.visualOwners.keys) {
                guard var owner = state.visualOwners[identifier],
                      sample.sequence >= owner.minimumSequence
                else { continue }
                owner.minimumSequence = 0
                if let waiter = owner.waiter {
                    waiters.append(waiter)
                    owner.waiter = nil
                }
                state.visualOwners[identifier] = owner
            }
            return waiters
        }
        for waiter in waiters {
            waiter.finish(with: .success(sample))
        }
    }

    private func latestVisualSample(for identifier: UUID) async throws -> PlatformVisualSample {
        let waiter = VisualSampleWait()
        let cancellation = TrailError(
            code: .cancelled,
            message: "The visual observation wait was cancelled."
        )
        return try await withTaskCancellationHandler {
            let result: Result<PlatformVisualSample, TrailError> = await withCheckedContinuation {
                continuation in
                waiter.install(continuation)
                guard !waiter.isFinished else { return }

                let immediate = state.withLock {
                    state -> Result<PlatformVisualSample, TrailError>? in
                    if state.stopped {
                        return .failure(state.terminalError ?? TrailError(
                            code: .cancelled,
                            message: "The iOS Simulator stream hub is closed."
                        ))
                    }
                    guard var owner = state.visualOwners[identifier] else {
                        return .failure(TrailError(
                            code: .cancelled,
                            message: "The visual observation subscription is closed."
                        ))
                    }
                    if let sample = state.latestVisualSample,
                       sample.sequence >= owner.minimumSequence
                    {
                        owner.minimumSequence = 0
                        state.visualOwners[identifier] = owner
                        return .success(sample)
                    }
                    guard owner.waiter == nil else {
                        return .failure(TrailError(
                            code: .claimConflict,
                            message: "A visual subscription supports only one pending latest call."
                        ))
                    }
                    guard !waiter.isFinished else { return .failure(cancellation) }
                    owner.waiter = waiter
                    state.visualOwners[identifier] = owner
                    return nil
                }
                if let immediate { waiter.finish(with: immediate) }
            }
            return try result.get()
        } onCancel: {
            waiter.finish(with: .failure(cancellation))
            self.removeVisualWait(waiter, for: identifier)
        }
    }

    private func removeVisualWait(_ waiter: VisualWaiter, for identifier: UUID) {
        state.withLock { state in
            guard var owner = state.visualOwners[identifier], owner.waiter === waiter else {
                return
            }
            owner.waiter = nil
            state.visualOwners[identifier] = owner
        }
    }

    private func requestKeyframe() {
        mediaQueue.async { [weak self] in
            guard let self else { return }
            let shouldRequest = self.state.withLock { state -> Bool in
                guard !state.stopped, !state.videoMailboxes.isEmpty else { return false }
                state.forceKeyframe = true
                state.forceKeyframeNeedsConfirmation = true
                guard !state.keyframeCaptureRequested else { return false }
                state.keyframeCaptureRequested = true
                return true
            }
            if shouldRequest { self.source.requestCurrentFrame() }
        }
    }

    private func removeVideoSubscriber(_ identifier: UUID) {
        mediaQueue.async { [weak self] in
            guard let self else { return }
            let removal = self.state.withLock { state -> (
                encoder: (any IOSSimulatorH264Encoding)?,
                subscriberCount: Int,
                becameEmpty: Bool
            ) in
                state.videoMailboxes.removeValue(forKey: identifier)
                guard state.videoMailboxes.isEmpty else {
                    return (nil, state.videoMailboxes.count, false)
                }
                state.pendingFrame = nil
                state.latestConfiguration = nil
                state.forceKeyframe = true
                state.forceKeyframeNeedsConfirmation = true
                state.encoderGeneration &+= 1
                state.inFlightEncoderGeneration = nil
                defer { state.encoder = nil }
                return (state.encoder, 0, true)
            }
            self.metricsRecorder.setActiveSubscriberCount(removal.subscriberCount)
            if removal.becameEmpty {
                self.metricsRecorder.setActiveEncoder(false)
                self.metricsRecorder.setEncodeInFlight(false)
                self.metricsRecorder.setPendingFrame(false)
            }
            removal.encoder?.invalidate()
            if removal.becameEmpty { self.companion.reset() }
            self.stopSourceIfIdle()
        }
    }

    private func removeVisualSubscriber(_ identifier: UUID) {
        mediaQueue.async { [weak self] in
            guard let self else { return }
            let waiter = self.state.withLock { state -> VisualWaiter? in
                let owner = state.visualOwners.removeValue(forKey: identifier)
                if state.visualOwners.isEmpty { state.latestVisualSample = nil }
                return owner?.waiter
            }
            waiter?.finish(with: .failure(TrailError(
                code: .cancelled,
                message: "The visual observation subscription was cancelled."
            )))
            self.stopSourceIfIdle()
        }
    }

    private func stopSourceIfIdle() {
        let shouldStop = state.withLock { state -> Bool in
            guard state.videoMailboxes.isEmpty, state.visualOwners.isEmpty,
                  state.videoRecorders.isEmpty, state.frameListeners.isEmpty, state.sourceRunning
            else { return false }
            state.sourceRunning = false
            return true
        }
        if shouldStop {
            state.withLock { state -> ScreenStreamWatchdog? in
                defer { state.watchdog = nil }
                return state.watchdog
            }?.stop()
            source.stop()
            metricsRecorder.setActiveSource(false)
        }
    }

    private func handleSourceTerminal(_ error: TrailError) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        finishOnMediaQueue(throwing: error)
    }

    private func finishOnMediaQueue(throwing error: TrailError?) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        IOSSimulatorLog.runtime.notice(
            "Screen stream hub finishing code=\(error?.code.rawValue ?? "none", privacy: .private) message=\(error?.message ?? "", privacy: .private)"
        )
        let terminal = state.withLock { state -> (
            [BoundedScreenStreamMailbox], [VisualWaiter],
            (any IOSSimulatorH264Encoding)?, Bool, [AsyncStream<Void>.Continuation],
            ScreenStreamWatchdog?
        )? in
            guard !state.stopped else { return nil }
            state.stopped = true
            state.terminalError = error
            let mailboxes = Array(state.videoMailboxes.values)
            let visualWaiters = state.visualOwners.values.compactMap(\.waiter)
            let encoder = state.encoder
            let sourceRunning = state.sourceRunning
            state.recordingTarget = nil
            let watchdog = state.watchdog
            state.watchdog = nil
            let frameListeners = Array(state.frameListeners.values)
            state.frameListeners.removeAll()
            state.videoMailboxes.removeAll()
            state.visualOwners.removeAll()
            // A video's owner stops it and still gets its files closed.
            state.videoRecorders.removeAll()
            state.latestVisualSample = nil
            state.latestConfiguration = nil
            state.pendingFrame = nil
            state.encoder = nil
            state.inFlightEncoderGeneration = nil
            state.encoderGeneration &+= 1
            state.sourceRunning = false
            return (mailboxes, visualWaiters, encoder, sourceRunning, frameListeners, watchdog)
        }
        guard let terminal else { return }
        metricsRecorder.setActiveSubscriberCount(0)
        metricsRecorder.setActiveSource(false)
        metricsRecorder.setActiveEncoder(false)
        metricsRecorder.setEncodeInFlight(false)
        metricsRecorder.setPendingFrame(false)
        terminal.2?.invalidate()
        terminal.5?.stop()
        companion.reset()
        if terminal.3 { source.stop() }
        for mailbox in terminal.0 {
            if let error {
                mailbox.finish(throwing: .producerFailure(error))
            } else {
                mailbox.cancel()
            }
        }
        let visualError = error ?? TrailError(
            code: .cancelled,
            message: "The iOS Simulator stream hub was shut down."
        )
        for waiter in terminal.1 {
            waiter.finish(with: .failure(visualError))
        }
        for listener in terminal.4 { listener.finish() }
    }

    /// Published stream geometry is always upright (viewport and pixels as the user sees them)
    /// and keeps the declared `display`, whose native buffer and rotation describe the panel's
    /// digitizer space. A frame is either already upright (its shape matches the declared
    /// upright pixels) or the panel's native buffer, which the encoder turns upright by
    /// `display.contentRotation`: the encoded stream is always upright.
    static func geometry(
        for frame: IOSSimulatorFramebuffer,
        declared: ScreenGeometry
    ) throws -> ScreenGeometry {
        if let display = declared.display, let upright = declared.pixelSize {
            if upright.width == frame.width, upright.height == frame.height {
                return declared
            }
            let tolerance = IOSSimulatorFramebufferSource.panelSizeTolerance
            let frameIsUpright = abs(upright.width - frame.width) <= tolerance
                && abs(upright.height - frame.height) <= tolerance
            let quarterTurned = !frameIsUpright && display.contentRotation % 2 == 1
            let uprightWidth = quarterTurned ? frame.height : frame.width
            let uprightHeight = quarterTurned ? frame.width : frame.height
            return try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(
                    x: 0,
                    y: 0,
                    width: Double(uprightWidth) / declared.scale,
                    height: Double(uprightHeight) / declared.scale
                ),
                pixelSize: ScreenPixelSize(width: uprightWidth, height: uprightHeight),
                scale: declared.scale,
                devicePhysicalOrientation: declared.devicePhysicalOrientation,
                display: display
            )
        }
        if declared.pixelSize?.width == frame.width,
           declared.pixelSize?.height == frame.height
        {
            return declared
        }
        return try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(frame.width) / declared.scale,
                height: Double(frame.height) / declared.scale
            ),
            pixelSize: ScreenPixelSize(width: frame.width, height: frame.height),
            scale: declared.scale,
            devicePhysicalOrientation: declared.devicePhysicalOrientation
        )
    }

    private static func trailError(_ error: any Error, message: String) -> TrailError {
        if let error = error as? TrailError { return error }
        return TrailError(
            code: .hostTransportUnavailable,
            message: message,
            retryable: true
        )
    }
}

private final class VisualSampleWait: Sendable {
    typealias Continuation = CheckedContinuation<
        Result<PlatformVisualSample, TrailError>, Never
    >

    private enum State {
        case pending
        case waiting(Continuation)
        case finished(Result<PlatformVisualSample, TrailError>)
    }

    private let state = Mutex<State>(.pending)

    var isFinished: Bool {
        state.withLock { state in
            if case .finished = state { return true }
            return false
        }
    }

    func install(_ continuation: Continuation) {
        let immediate = state.withLock { state -> Result<PlatformVisualSample, TrailError>? in
            switch state {
            case .pending:
                state = .waiting(continuation)
                return nil
            case .waiting:
                preconditionFailure("A visual sample wait continuation can only be installed once.")
            case let .finished(result):
                return result
            }
        }
        if let immediate { continuation.resume(returning: immediate) }
    }

    func finish(with result: Result<PlatformVisualSample, TrailError>) {
        let continuation = state.withLock { state -> Continuation? in
            switch state {
            case .pending:
                state = .finished(result)
                return nil
            case let .waiting(continuation):
                state = .finished(result)
                return continuation
            case .finished:
                return nil
            }
        }
        continuation?.resume(returning: result)
    }
}

private final class HubScreenStreamSubscription: PlatformScreenStreamSubscription, Sendable {
    private let mailbox: BoundedScreenStreamMailbox
    private let onCancel: @Sendable () -> Void
    private let cancelled = Mutex<Bool>(false)

    init(
        mailbox: BoundedScreenStreamMailbox,
        onCancel: @escaping @Sendable () -> Void
    ) {
        self.mailbox = mailbox
        self.onCancel = onCancel
    }

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        try await mailbox.next()
    }
    func requestKeyframe() { mailbox.requestKeyframe() }

    func cancel() {
        let shouldCancel = cancelled.withLock { cancelled -> Bool in
            guard !cancelled else { return false }
            cancelled = true
            return true
        }
        guard shouldCancel else { return }
        mailbox.cancel()
        onCancel()
    }
}

private final class HubVisualObservationSubscription: PlatformVisualObservationSubscription,
    Sendable
{
    private let latestOperation: @Sendable () async throws -> PlatformVisualSample
    private let onCancel: @Sendable () -> Void
    private let cancelled = Mutex<Bool>(false)

    init(
        latest: @escaping @Sendable () async throws -> PlatformVisualSample,
        onCancel: @escaping @Sendable () -> Void
    ) {
        latestOperation = latest
        self.onCancel = onCancel
    }

    func latest() async throws -> PlatformVisualSample {
        guard !cancelled.withLock({ $0 }) else {
            throw TrailError(
                code: .cancelled,
                message: "The visual observation subscription is closed."
            )
        }
        return try await latestOperation()
    }

    func cancel() {
        let shouldCancel = cancelled.withLock { cancelled -> Bool in
            guard !cancelled else { return false }
            cancelled = true
            return true
        }
        if shouldCancel { onCancel() }
    }
}
