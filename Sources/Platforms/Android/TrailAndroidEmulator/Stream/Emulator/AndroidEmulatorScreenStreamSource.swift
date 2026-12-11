#if canImport(VideoToolbox) || os(Linux)
    #if canImport(CoreMedia)
        import CoreMedia
        import CoreVideo
    #endif
    import Foundation
    import Synchronization
    import TrailAndroidEmulatorControl
    import TrailAndroidShared
    import TrailH264Encoding
    import TrailRuntime

    /// The Android mirror over the Emulator's own gRPC screen stream, encoded on the host
    /// (VideoToolbox on the Mac, libavcodec on Linux).
    ///
    /// The Emulator composes the screen on the host, so it shows what no capture inside the guest
    /// can: `FLAG_SECURE` windows (PIN, pattern, fingerprint enrollment, banking apps) and the boot
    /// animation while the guest reboots. Nothing of Trail runs in the guest for video.
    ///
    /// Frames arrive push-on-change through a shared mapping (MMAP), are turned upright for the
    /// interface's rotation, converted to the encoder's input and encoded as low-latency H.264.
    /// The interface rotation comes from the guest's `configuration_changed` log signal (the
    /// Emulator frame follows only the physical rotation).
    final class AndroidEmulatorScreenStreamSource: AndroidScreenStreamSourcing, Sendable {
        struct Configuration: Sendable {
            /// The frame's long side; the Emulator scales into a square bound so either orientation
            /// fits (720×1600 on a 1080×2400 panel).
            var maximumSize = 1_600
            var encoder = H264EncoderConfiguration(targetFrameRate: 60, averageBitRate: 8_000_000)
            /// The guest reports a fold's new panel some time after its frames change; about 1.5 s
            /// covers it. Only a foldable reads live geometry, and the MMAP keeps just the last
            /// frame, so the wait holds the mirror's picture without piling video up. Slept on the
            /// source's `RuntimeClock`.
            var liveGeometryRetryDelays: [Duration] = [
                .zero, .milliseconds(100), .milliseconds(200), .milliseconds(300), .milliseconds(400),
                .milliseconds(500),
            ]
        }

        /// The Session's Emulator connection (or a fake): the stream rides it.
        typealias ConnectionProvider = @Sendable () throws -> any AndroidEmulatorScreenCapturing
        /// The interface's `Surface.ROTATION_*` (0...3), read from the guest.
        typealias RotationReader = @Sendable () async throws -> Int
        /// The device's current geometry (a foldable changes panel, size and density under a
        /// running stream); nil keeps the geometry the stream opened with.
        typealias GeometryResolver = @Sendable () async throws -> ScreenGeometry

        private enum Phase { case idle, running, stopped }

        private struct State {
            var phase: Phase = .idle
            var pipeline: AndroidEmulatorStreamPipeline?
            var task: Task<Void, Never>?
        }

        private let serial: String
        private let connection: ConnectionProvider
        private let mappingURL: URL
        private let rotationSignal: any AndroidDisplayRotationSignaling
        private let readRotation: RotationReader
        private let liveGeometry: GeometryResolver?
        private let compressionFactory: any H264CompressionSessionFactory
        private let configuration: Configuration
        private let clock: any RuntimeClock
        private let state = Mutex(State())

        init(
            serial: String,
            connection: @escaping ConnectionProvider,
            mappingURL: URL,
            rotationSignal: any AndroidDisplayRotationSignaling,
            readRotation: @escaping RotationReader,
            liveGeometry: GeometryResolver? = nil,
            compressionFactory: any H264CompressionSessionFactory = makeHostH264CompressionSessionFactory(),
            configuration: Configuration = .init(),
            clock: any RuntimeClock = ContinuousRuntimeClock()
        ) {
            self.serial = serial
            self.connection = connection
            self.mappingURL = mappingURL
            self.rotationSignal = rotationSignal
            self.readRotation = readRotation
            self.liveGeometry = liveGeometry
            self.compressionFactory = compressionFactory
            self.configuration = configuration
            self.clock = clock
        }

        func start(
            declaredGeometry: ScreenGeometry,
            onEvent: @escaping @Sendable (AndroidScreenStreamSourceEvent) -> Void,
            onTerminal: @escaping @Sendable (TrailError) -> Void
        ) throws {
            let pipeline = AndroidEmulatorStreamPipeline(
                serial: serial,
                declaredGeometry: declaredGeometry,
                connection: connection,
                mappingURL: mappingURL,
                rotationSignal: rotationSignal,
                readRotation: readRotation,
                liveGeometry: liveGeometry,
                compressionFactory: compressionFactory,
                configuration: configuration,
                clock: clock,
                callbacks: AndroidStreamSourceCallbacks(onEvent: onEvent, onTerminal: onTerminal)
            )
            try state.withLock { state in
                guard state.phase == .idle else {
                    throw TrailError(
                        code: .claimConflict,
                        message: "The Android Emulator stream source may only be started once."
                    )
                }
                state.phase = .running
                state.pipeline = pipeline
            }
            let task = Task { await pipeline.run() }
            let kept = state.withLock { state -> Bool in
                guard state.phase == .running else { return false }
                state.task = task
                return true
            }
            if !kept { task.cancel() }
        }

        func requestKeyframe() {
            guard let pipeline = runningPipeline() else { return }
            Task { await pipeline.requestKeyframe() }
        }

        func requestVisualSample() {
            guard let pipeline = runningPipeline() else { return }
            Task { await pipeline.requestVisualSample() }
        }

        func stop() async -> SessionTeardownReport {
            let (pipeline, task) = state.withLock { state -> (AndroidEmulatorStreamPipeline?, Task<Void, Never>?) in
                state.phase = .stopped
                return (state.pipeline, state.task)
            }
            task?.cancel()
            await task?.value
            if let pipeline { return await pipeline.shutdown() }
            return mappingAbsenceReport()
        }

        func recoverAbsence(guestSerial _: String?) async -> SessionTeardownReport {
            _ = await stop()
            return mappingAbsenceReport()
        }

        private func runningPipeline() -> AndroidEmulatorStreamPipeline? {
            state.withLock { $0.phase == .running ? $0.pipeline : nil }
        }

        /// The mapping file is the only resource this source leaves on disk.
        private func mappingAbsenceReport() -> SessionTeardownReport {
            AndroidEmulatorStreamPipeline.absenceReport(
                removed: AndroidEmulatorFrameMapping.removeFile(at: mappingURL)
            )
        }
    }

    /// Serializes the producer's callbacks in emission order, and silences them after stop or the
    /// first terminal.
    actor AndroidStreamSourceCallbacks {
        private var onEvent: (@Sendable (AndroidScreenStreamSourceEvent) -> Void)?
        private var onTerminal: (@Sendable (TrailError) -> Void)?

        init(
            onEvent: @escaping @Sendable (AndroidScreenStreamSourceEvent) -> Void,
            onTerminal: @escaping @Sendable (TrailError) -> Void
        ) {
            self.onEvent = onEvent
            self.onTerminal = onTerminal
        }

        func emit(_ event: AndroidScreenStreamSourceEvent) {
            onEvent?(event)
        }

        func finish(_ error: TrailError) {
            let callback = onTerminal
            stop()
            callback?(error)
        }

        func stop() {
            onEvent = nil
            onTerminal = nil
        }
    }

    /// The stream's work, one actor: frames, rotation changes, keyframe and visual requests. Every
    /// section that converts, encodes or emits runs under one gate, so packets leave in order
    /// (configuration before its keyframe, nothing of an old epoch after a new one).
    actor AndroidEmulatorStreamPipeline {
        /// What the current epoch encodes: the frame's shape and rotations, and the geometry the
        /// stream declares for it. Any change is a new epoch with its own encoder session.
        private struct Layout: Equatable {
            let frameWidth: Int
            let frameHeight: Int
            let physicalRotation: AndroidEmulatorScreenRotation
            let surfaceRotation: Int
            let turns: Int
            let geometry: ScreenGeometry
        }

        private struct Encoder {
            let generation: UInt64
            let epoch: ScreenStreamEpoch
            let session: any H264CompressionSession
            var frameIndex: Int64 = 0
        }

        private let serial: String
        private var declaredGeometry: ScreenGeometry
        private let connection: AndroidEmulatorScreenStreamSource.ConnectionProvider
        private let mappingURL: URL
        private let rotationSignal: any AndroidDisplayRotationSignaling
        private let readRotation: AndroidEmulatorScreenStreamSource.RotationReader
        private let liveGeometry: AndroidEmulatorScreenStreamSource.GeometryResolver?
        private let compressionFactory: any H264CompressionSessionFactory
        private let configuration: AndroidEmulatorScreenStreamSource.Configuration
        private let clock: any RuntimeClock
        private let callbacks: AndroidStreamSourceCallbacks
        private let converter = AndroidEmulatorFrameConverter()
        private let mediaQueue: DispatchQueue
        private let metrics = ScreenStreamProducerMetricsRecorder()

        private var mapping: AndroidEmulatorFrameMapping?
        private var surfaceRotation: Int?
        private var layout: Layout?
        private var encoder: Encoder?
        private var encoderGeneration: UInt64 = 0
        /// The newest frame (pixels empty when they live in the mapping), re-rendered when the
        /// rotation changes after the screen went still.
        private var lastFrame: AndroidEmulatorScreenFrame?
        private var lastBuffer: H264EncoderFrame?
        private var keyframePending = true
        private var visualPending = false
        /// Producer statistics follow the iOS cadence: the first keyframe, then at most every
        /// 30 encoded frames and 500 ms, so `trail stream` and the UI read the same numbers.
        private var statisticsEncodedFrameCount: UInt64 = 0
        private var lastStatistics: (encodedFrames: UInt64, at: UInt64)?
        private var stopped = false
        private var gateBusy = false
        private var gateWaiters: [CheckedContinuation<Void, Never>] = []
        private var shutdownReport: SessionTeardownReport?
        /// Frame-silence watchdog (K2): the Emulator sends nothing for a still screen, so after a
        /// silence a screenshot is compared with the last frame; a different picture, or a probe
        /// that gets no answer, ends the stream with a retryable error and the client reconnects.
        private var watchdog: ScreenStreamWatchdog?

        init(
            serial: String,
            declaredGeometry: ScreenGeometry,
            connection: @escaping AndroidEmulatorScreenStreamSource.ConnectionProvider,
            mappingURL: URL,
            rotationSignal: any AndroidDisplayRotationSignaling,
            readRotation: @escaping AndroidEmulatorScreenStreamSource.RotationReader,
            liveGeometry: AndroidEmulatorScreenStreamSource.GeometryResolver?,
            compressionFactory: any H264CompressionSessionFactory,
            configuration: AndroidEmulatorScreenStreamSource.Configuration,
            clock: any RuntimeClock,
            callbacks: AndroidStreamSourceCallbacks
        ) {
            self.serial = serial
            self.declaredGeometry = declaredGeometry
            self.connection = connection
            self.mappingURL = mappingURL
            self.rotationSignal = rotationSignal
            self.readRotation = readRotation
            self.liveGeometry = liveGeometry
            self.compressionFactory = compressionFactory
            self.configuration = configuration
            self.clock = clock
            self.callbacks = callbacks
            mediaQueue = DispatchQueue(label: "app.vivaz.trail.android-emulator-stream.\(serial)")
        }

        // MARK: Run

        func run() async {
            // The watchdog must not outlive run() on any path: a late tick would call `finish` again.
            defer {
                watchdog?.stop()
                watchdog = nil
            }
            do {
                let size = configuration.maximumSize
                try AndroidEmulatorFramesDirectory.preparePrivate(mappingURL.deletingLastPathComponent())
                let mapping = try AndroidEmulatorFrameMapping(url: mappingURL, byteCount: size * size * 4)
                self.mapping = mapping
                metrics.setActiveSource(true)
                surfaceRotation = try await readRotation()
                let frames = try connection().screenFrames(
                    format: .rgb888,
                    maximumWidth: size,
                    maximumHeight: size,
                    display: 0,
                    sharedMemoryHandle: mapping.handle,
                    bufferingPolicy: .bufferingNewest(1)
                )
                startWatchdog()
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await self.consume(frames) }
                    group.addTask { await self.watchRotation() }
                    defer { group.cancelAll() }
                    try await group.next()
                }
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The Android Emulator screen stream ended.",
                    retryable: true,
                    details: [.init(key: "serial", value: serial)]
                )
            } catch {
                guard !Task.isCancelled, !stopped else { return }
                Self.debugLog("android_emulator_stream_failed serial=\(serial) cause=\(String(describing: error))")
                await callbacks.finish(Self.trailError(error))
            }
        }

        private func consume(_ frames: AsyncThrowingStream<AndroidEmulatorScreenFrame, any Error>) async throws {
            for try await frame in frames {
                try Task.checkCancellation()
                // An inactive display's empty frame is still the Emulator talking.
                watchdog?.noteFrame(.liveness)
                guard !frame.isEmptyFrame else { continue }
                try await exclusive { try await self.ingest(frame) }
            }
        }

        /// Re-reads the interface rotation on every configuration change the guest logs. A log
        /// stream that dies is reopened (debug-logged): the mirror keeps the frame's own rotation
        /// meanwhile.
        private func watchRotation() async {
            while !Task.isCancelled {
                do {
                    let source = try await rotationSignal.changes()
                    do {
                        for try await _ in source.events {
                            try Task.checkCancellation()
                            await rotationMayHaveChanged()
                        }
                        await source.close()
                    } catch {
                        await source.close()
                        throw error
                    }
                } catch is CancellationError {
                    return
                } catch {
                    Self.debugLog(
                        "android_emulator_rotation_signal_failed serial=\(serial) cause=\(String(describing: error))"
                    )
                }
                do {
                    try await clock.sleep(for: .seconds(1))
                } catch {
                    return
                }
            }
        }

        private func rotationMayHaveChanged() async {
            let rotation: Int
            do {
                rotation = try await readRotation()
            } catch {
                Self.debugLog(
                    "android_emulator_rotation_read_failed serial=\(serial) cause=\(String(describing: error))"
                )
                return
            }
            guard rotation != surfaceRotation else { return }
            Self.debugLog("android_emulator_rotation_changed serial=\(serial) from=\(surfaceRotation.map(String.init) ?? "none") to=\(rotation)")
            surfaceRotation = rotation
            // A turn whose last frame already arrived would otherwise stay on its side until the
            // screen changes again.
            guard let lastFrame else { return }
            do {
                try await exclusive { try await self.ingest(lastFrame) }
            } catch {
                Self.debugLog(
                    "android_emulator_rotation_rerender_failed serial=\(serial) cause=\(String(describing: error))"
                )
            }
        }

        // MARK: Stall watchdog

        private func startWatchdog() {
            let watchdog = ScreenStreamWatchdog(
                timing: .androidEmulator,
                clock: clock,
                probe: { [weak self] in await self?.probeScreen() },
                restart: { [weak self] reason in
                    guard let self else { return }
                    Task { await self.restartAfterStall(reason: reason) }
                }
            )
            self.watchdog?.stop()
            self.watchdog = watchdog
            watchdog.start()
        }

        /// Compares a screenshot (same scale and format as the stream) with the last frame
        /// received. A still screen is equal; nil (screenshot failed, mapping gone) is an
        /// unanswered probe.
        private func probeScreen() async -> ScreenStreamStallPolicy.ProbeVerdict? {
            guard !stopped else { return nil }
            let size = configuration.maximumSize
            let shot: AndroidEmulatorScreenFrame
            do {
                shot = try await connection().screenshot(
                    format: .rgb888, maximumWidth: size, maximumHeight: size, display: 0
                )
            } catch {
                Self.debugLog("android_emulator_stall_probe_failed serial=\(serial) cause=\(String(describing: error))")
                return nil
            }
            guard !stopped else { return nil }
            // An inactive display has nothing to show: nothing to be stale against.
            if shot.isEmptyFrame { return .unchanged }
            guard let last = lastFrame else { return .differs }
            guard let bytesPerPixel = shot.format.bytesPerPixel,
                  shot.width == last.width, shot.height == last.height,
                  shot.rotation == last.rotation
            else { return .differs }
            let byteCount = shot.width * shot.height * bytesPerPixel
            guard shot.pixels.count >= byteCount else { return nil }
            let equal: Bool
            if last.pixels.isEmpty {
                guard let mapping, let base = mapping.base, byteCount <= mapping.byteCount else {
                    return nil
                }
                equal = shot.pixels.withUnsafeBytes { memcmp(base, $0.baseAddress!, byteCount) == 0 }
            } else {
                guard last.pixels.count >= byteCount else { return .differs }
                equal = shot.pixels.withUnsafeBytes { shotBytes in
                    last.pixels.withUnsafeBytes { memcmp(shotBytes.baseAddress!, $0.baseAddress!, byteCount) == 0 }
                }
            }
            return equal ? .unchanged : .differs
        }

        private func restartAfterStall(reason: ScreenStreamStallPolicy.Reason) async {
            guard !stopped else { return }
            Self.debugLog(
                "android_emulator_stream_restart serial=\(serial) reason=\(reason.trailLogText)"
            )
            await callbacks.finish(TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator screen stream stalled.",
                retryable: true,
                details: [
                    .init(key: "serial", value: serial),
                    .init(key: "cause", value: reason.trailLogText),
                ]
            ))
        }

        // MARK: Requests

        /// An idle screen sends no frames (push-on-change), so a new decoder gets the last frame
        /// re-encoded as an IDR instead of waiting for the next change.
        func requestKeyframe() async {
            keyframePending = true
            guard let lastBuffer, encoder != nil else { return }
            do {
                try await exclusive { try await self.encode(lastBuffer, capturedAt: self.clock.now()) }
            } catch {
                Self.debugLog("android_emulator_keyframe_failed serial=\(serial) cause=\(String(describing: error))")
            }
        }

        func requestVisualSample() async {
            guard let lastBuffer, let layout else {
                visualPending = true
                return
            }
            await emitVisual(lastBuffer, geometry: layout.geometry)
        }

        // MARK: Frames

        private func ingest(_ frame: AndroidEmulatorScreenFrame) async throws {
            guard !stopped, let surfaceRotation else { return }
            let capturedAt = clock.now()
            let turns = AndroidEmulatorFrameRotation.uprightTurns(
                frame: frame.rotation,
                surfaceRotation: surfaceRotation
            )
            if let layout,
               layout.frameWidth == frame.width, layout.frameHeight == frame.height,
               layout.physicalRotation == frame.rotation, layout.surfaceRotation == surfaceRotation
            {
                // Same epoch.
            } else {
                try await beginEpoch(for: frame, surfaceRotation: surfaceRotation, turns: turns)
            }
            let buffer = try convert(frame, turns: turns)
            lastFrame = frame
            lastBuffer = buffer
            if let epoch = encoder?.epoch { metrics.recordCapturedFrame(epoch: epoch) }
            try await encode(buffer, capturedAt: capturedAt)
            if visualPending, let layout {
                visualPending = false
                await emitVisual(buffer, geometry: layout.geometry)
            }
        }

        private func convert(_ frame: AndroidEmulatorScreenFrame, turns: Int) throws -> H264EncoderFrame {
            guard let bytesPerPixel = frame.format.bytesPerPixel else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "The Android Emulator streamed a frame format Trail cannot encode."
                )
            }
            let byteCount = frame.width * frame.height * bytesPerPixel
            if frame.pixels.isEmpty {
                guard let mapping, let base = mapping.base, byteCount <= mapping.byteCount else {
                    throw TrailError(
                        code: .protocolMismatch,
                        message: "The Android Emulator frame does not fit its shared mapping.",
                        details: [.init(key: "frame", value: "\(frame.width)x\(frame.height)")]
                    )
                }
                return try converter.upright(
                    pixels: UnsafeRawPointer(base), format: frame.format,
                    width: frame.width, height: frame.height, clockwiseTurns: turns
                )
            }
            guard frame.pixels.count >= byteCount else {
                throw TrailError(code: .protocolMismatch, message: "The Android Emulator frame is truncated.")
            }
            return try frame.pixels.withUnsafeBytes { raw in
                try converter.upright(
                    pixels: raw.baseAddress!, format: frame.format,
                    width: frame.width, height: frame.height, clockwiseTurns: turns
                )
            }
        }

        /// A new shape or rotation: the geometry is resolved again and the encoder restarts, so
        /// the first packet of the epoch is its configuration and an IDR.
        private func beginEpoch(
            for frame: AndroidEmulatorScreenFrame,
            surfaceRotation: Int,
            turns: Int
        ) async throws {
            let upright = AndroidEmulatorFrameConverter.uprightSize(
                width: frame.width, height: frame.height, clockwiseTurns: turns
            )
            let geometryStart = clock.now()
            let declared = await currentDeclaredGeometry(width: upright.width, height: upright.height)
            let geometry: ScreenGeometry
            if liveGeometry == nil {
                // One panel: the display is the interface's turn this epoch is drawn at, not the
                // one declared before the guest turned.
                geometry = try AndroidSingleDisplay.geometry(
                    AndroidStreamGeometry.encoded(
                        width: upright.width, height: upright.height, declared: try declared.withoutDisplay()
                    ),
                    surfaceRotation: surfaceRotation,
                    native: AndroidSingleDisplay.nativePixelSize(of: declared, surfaceRotation: surfaceRotation)
                )
            } else {
                geometry = try AndroidStreamGeometry.encoded(
                    width: upright.width, height: upright.height,
                    declared: AndroidStreamGeometry.declared(declared, surfaceRotation: surfaceRotation)
                )
            }
            let sessionStart = clock.now()
            layout = Layout(
                frameWidth: frame.width,
                frameHeight: frame.height,
                physicalRotation: frame.rotation,
                surfaceRotation: surfaceRotation,
                turns: turns,
                geometry: geometry
            )
            encoder?.session.invalidate()
            encoderGeneration &+= 1
            let epoch = try ScreenStreamEpoch(rawValue: encoderGeneration)
            metrics.beginEpoch(epoch)
            encoder = Encoder(
                generation: encoderGeneration,
                epoch: epoch,
                session: try compressionFactory.makeSession(
                    width: upright.width,
                    height: upright.height,
                    configuration: configuration.encoder,
                    mediaQueue: mediaQueue,
                    metricsRecorder: metrics,
                    clock: clock
                )
            )
            let sessionEnd = clock.now()
            Self.debugLog(
                "android_emulator_stream_epoch serial=\(serial) frame=\(frame.width)x\(frame.height) "
                    + "physical=\(frame.rotation) surface=\(surfaceRotation) turns=\(turns) "
                    + "video=\(upright.width)x\(upright.height) "
                    + "geometryMs=\(Self.milliseconds(from: geometryStart, to: sessionStart)) "
                    + "encoderMs=\(Self.milliseconds(from: sessionStart, to: sessionEnd))"
            )
            metrics.setActiveEncoder(true)
            keyframePending = true
        }

        /// The geometry the stream declares: a foldable's live one (its panel can change), read
        /// again while it contradicts the video's shape (the guest mid-switch); otherwise the one
        /// the stream opened with, turned by the encoder when the interface turned.
        ///
        /// A reading that differs from the video only by a quarter turn is the panel the video
        /// shows, not yet turned (a fold followed at once by a turn the guest has not reported):
        /// it names the panel better than the geometry from before the fold, and `encoded` turns it.
        private func currentDeclaredGeometry(width: Int, height: Int) async -> ScreenGeometry {
            guard let liveGeometry else { return declaredGeometry }
            var unturnedPanel: ScreenGeometry?
            for (attempt, delay) in configuration.liveGeometryRetryDelays.enumerated() {
                if delay > .zero {
                    do {
                        try await clock.sleep(for: delay)
                    } catch {
                        Self.debugLog(
                            "android_emulator_live_geometry_wait_cancelled serial=\(serial) attempt=\(attempt)"
                        )
                        break
                    }
                }
                do {
                    let live = try await liveGeometry()
                    if AndroidStreamGeometry.sameShape(live, width: width, height: height) {
                        declaredGeometry = live
                        return live
                    }
                    if AndroidStreamGeometry.sameShape(live, width: height, height: width) {
                        unturnedPanel = live
                    }
                    Self.debugLog(
                        "android_emulator_live_geometry_disagrees serial=\(serial) attempt=\(attempt) "
                            + "live=\(live.pixelSize.map { "\($0.width)x\($0.height)" } ?? "none") video=\(width)x\(height)"
                    )
                } catch {
                    Self.debugLog(
                        "android_emulator_live_geometry_unresolved serial=\(serial) attempt=\(attempt) "
                            + "cause=\(String(describing: error))"
                    )
                }
            }
            if let unturnedPanel {
                Self.debugLog(
                    "android_emulator_live_geometry_unturned_panel serial=\(serial) "
                        + "live=\(unturnedPanel.pixelSize.map { "\($0.width)x\($0.height)" } ?? "none") video=\(width)x\(height)"
                )
                declaredGeometry = unturnedPanel
                return unturnedPanel
            }
            return declaredGeometry
        }

        // MARK: Encode

        private func encode(_ buffer: H264EncoderFrame, capturedAt: UInt64) async throws {
            guard var encoder, let layout, !stopped else { return }
            let force = keyframePending
            keyframePending = false
            let presentation = H264PresentationTime(
                value: encoder.frameIndex,
                timescale: Int32(configuration.encoder.targetFrameRate)
            )
            encoder.frameIndex += 1
            self.encoder = encoder
            let generation = encoder.generation
            let epoch = encoder.epoch
            let session = encoder.session
            let encodeStart = clock.now()
            metrics.recordCaptureToEncodeStart(
                epoch: epoch,
                durationNanoseconds: encodeStart >= capturedAt ? encodeStart - capturedAt : 0
            )
            metrics.setEncodeInFlight(true)
            defer { metrics.setEncodeInFlight(false) }
            let result = await withCheckedContinuation { continuation in
                session.encode(
                    pixelBuffer: buffer,
                    presentationTime: presentation,
                    epochRawValue: generation,
                    forceKeyframe: force
                ) { continuation.resume(returning: $0) }
            }
            // A session replaced meanwhile (new epoch, stop) fails its pending frames; they belong
            // to no stream any more.
            guard generation == self.encoder?.generation, !stopped else { return }
            switch result {
            case let .success(.encoded(output)):
                metrics.recordEncodedFrame(
                    epoch: epoch,
                    byteCount: output.payload.count,
                    isKeyframe: output.isKeyframe
                )
                if let configuration = output.decoderConfiguration {
                    await callbacks.emit(.packet(AndroidScreenStreamPacket(
                        kind: .configuration,
                        format: .avcc,
                        capturedAtMonotonicNanoseconds: capturedAt,
                        geometry: layout.geometry,
                        payload: configuration
                    )))
                }
                await callbacks.emit(.packet(AndroidScreenStreamPacket(
                    kind: output.isKeyframe ? .keyframe : .delta,
                    format: .avcc,
                    capturedAtMonotonicNanoseconds: capturedAt,
                    geometry: layout.geometry,
                    payload: output.payload
                )))
                await publishStatisticsIfDue(isKeyframe: output.isKeyframe, epoch: epoch)
                if force, !output.isKeyframe { keyframePending = true }
            case .success(.dropped):
                metrics.recordProducerDroppedFrame(epoch: epoch)
                if force { keyframePending = true }
            case let .failure(error):
                throw error
            }
        }

        private func publishStatisticsIfDue(isKeyframe: Bool, epoch: ScreenStreamEpoch) async {
            statisticsEncodedFrameCount &+= 1
            let now = clock.now()
            if let last = lastStatistics {
                guard statisticsEncodedFrameCount - last.encodedFrames >= 30,
                      now >= last.at, now - last.at >= 500_000_000
                else { return }
            } else {
                guard isKeyframe else { return }
            }
            lastStatistics = (statisticsEncodedFrameCount, now)
            await callbacks.emit(.statistics(metrics.snapshot(epoch: epoch)))
        }

        private func emitVisual(_ buffer: H264EncoderFrame, geometry: ScreenGeometry) async {
            do {
                let luma = try AndroidEmulatorFrameConverter.luma(of: buffer)
                await callbacks.emit(.visual(AndroidScreenStreamVisualFrame(
                    capturedAtMonotonicNanoseconds: clock.now(),
                    geometry: geometry,
                    luma: luma
                )))
            } catch {
                Self.debugLog("android_emulator_visual_sample_failed serial=\(serial) cause=\(String(describing: error))")
            }
        }

        // MARK: Teardown

        func shutdown() async -> SessionTeardownReport {
            if let shutdownReport { return shutdownReport }
            stopped = true
            watchdog?.stop()
            watchdog = nil
            await callbacks.stop()
            encoder?.session.invalidate()
            encoder = nil
            metrics.setActiveSource(false)
            metrics.setActiveEncoder(false)
            metrics.setEncodeInFlight(false)
            lastBuffer = nil
            lastFrame = nil
            let removed = mapping?.remove() ?? AndroidEmulatorFrameMapping.removeFile(at: mappingURL)
            mapping = nil
            let gate = gateWaiters
            gateWaiters = []
            for waiter in gate { waiter.resume() }
            let report = Self.absenceReport(removed: removed)
            shutdownReport = report
            return report
        }

        static func absenceReport(removed: Bool) -> SessionTeardownReport {
            removed
                ? SessionTeardownReport(resourceAbsenceProven: true)
                : SessionTeardownReport(
                    resourceAbsenceProven: false,
                    failures: [CleanupFailure(
                        resource: "android-emulator-frame-mapping",
                        code: .hostTransportUnavailable,
                        message: "The Android Emulator frame mapping file could not be removed."
                    )]
                )
        }

        // MARK: Gate

        /// Runs `body` alone: actor methods interleave at every await, and conversion, encode and
        /// emission must not.
        private func exclusive(_ body: () async throws -> Void) async throws {
            while gateBusy {
                await withCheckedContinuation { gateWaiters.append($0) }
                if stopped { return }
            }
            gateBusy = true
            defer {
                gateBusy = false
                if !gateWaiters.isEmpty { gateWaiters.removeFirst().resume() }
            }
            try await body()
        }

        private static func trailError(_ error: any Error) -> TrailError {
            if let error = error as? TrailError { return error }
            return TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator screen stream failed.",
                retryable: true,
                details: [.init(key: "causeType", value: String(reflecting: type(of: error)))]
            )
        }

        private static func milliseconds(from start: UInt64, to end: UInt64) -> UInt64 {
            end >= start ? (end - start) / 1_000_000 : 0
        }

        private static func debugLog(_ message: String) {
            AndroidLog.stream.debug("\(message, privacy: .private)")
        }
    }

    private extension AndroidEmulatorScreenFrame {
        /// 0×0 while the display is inactive (a folding panel, the screen off).
        var isEmptyFrame: Bool { width == 0 || height == 0 }
    }
#endif
