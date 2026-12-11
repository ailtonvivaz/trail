import Foundation
import Synchronization
import TrailRuntime

/// Records a live encoded screen stream (`PlatformScreenStreamSubscription`, HEVC or H.264 in AVCC
/// framing) straight into fragmented MP4 segments + `timeline.jsonl` without decoding or
/// re-encoding.
///
/// Shared by physical iOS (`IOSDeviceSessionConnection`, HEVC), physical Android
/// (`AndroidDeviceSessionConnection`, scrcpy's H.264) and the Android Emulator
/// (`AndroidEmulatorSessionConnection`, the mirror's H.264), on every host with a segment writer. Waits for the first synchronization point
/// (configuration + keyframe) before returning from `start(...)`, so `t = 0` is the first real
/// picture and a startup failure never leaves an empty Capture behind.
///
/// If the underlying stream terminates unexpectedly mid-recording (transport lost, `media_session_taken`,
/// scrcpy exit, writer error), every open segment is finalized cleanly so recorded frames stay valid,
/// `onDetach` runs immediately (freeing the iPhone's microphone), and `unexpectedTermination` resolves
/// with the `TrailError`.
package final class EncodedScreenVideoRecorder: PlatformScreenVideoRecording, Sendable {
    package static let defaultStartupTimeoutNanoseconds: UInt64 = 15_000_000_000
    package static let panelName = "panel-0"
    /// The stream mailbox a recording subscribes with: deeper than the mirror's, so a slow disk
    /// write does not drop the subscription.
    package static let mailboxChunks = 64
    package static let mailboxBytes = 8 * 1_024 * 1_024

    private struct ClosedSegment: Sendable {
        let file: String
        let pixelSize: ScreenPixelSize
        let codec: ScreenStreamCodec
        let startNanoseconds: UInt64
        let statistics: EncodedScreenVideoTrack.Statistics
    }

    private struct TerminationState {
        var resolved = false
        var error: TrailError?
        var waiters: [CheckedContinuation<TrailError?, Never>] = []
    }

    private actor Writer {
        private let directory: URL
        private let timeline: ScreenVideoTimeline
        private let clock: any RuntimeClock
        private let tracksChunkGeometry: Bool
        private let uprightQuarterTurns: @Sendable (ScreenGeometry) -> Int

        private var activeTrack: EncodedScreenVideoTrack?
        private var activeEpoch: ScreenStreamEpoch?
        private var activeFile: String?
        private var activeStartNanoseconds: UInt64 = 0
        private var segmentIndex = 0
        private var pendingConfiguration: EncodedScreenChunk?
        private var lastGeometry: ScreenGeometry?
        private var lastTurns: Int?
        private var closedSegments: [ClosedSegment] = []
        private var endedAtMonotonicNanoseconds: UInt64?
        private var finished = false

        init(
            directory: URL,
            timeline: ScreenVideoTimeline,
            clock: any RuntimeClock,
            tracksChunkGeometry: Bool,
            uprightQuarterTurns: @escaping @Sendable (ScreenGeometry) -> Int
        ) {
            self.directory = directory
            self.timeline = timeline
            self.clock = clock
            self.tracksChunkGeometry = tracksChunkGeometry
            self.uprightQuarterTurns = uprightQuarterTurns
        }

        func openInitial(
            configuration: EncodedScreenChunk,
            keyframe: EncodedScreenChunk,
            initialGeometry: ScreenGeometry
        ) throws {
            try openSegment(configuration: configuration, keyframe: keyframe)
            recordGeometry(initialGeometry, atMonotonicNanoseconds: keyframe.capturedAtMonotonicNanoseconds)
        }

        /// Processes one incoming stream chunk. Returns a `TrailError` only when a fatal writer or
        /// configuration failure ends recording.
        func handle(_ chunk: EncodedScreenChunk) async -> TrailError? {
            guard !finished else { return nil }
            switch chunk.kind {
            case .configuration:
                pendingConfiguration = chunk
                return nil

            case .keyframe:
                let configuration = pendingConfiguration
                if let configuration, configuration.epoch == chunk.epoch {
                    pendingConfiguration = nil
                    let sameFormat = activeTrack.map {
                        $0.codec == configuration.codec
                            && $0.configurationData == configuration.payload
                            && $0.visibleSize == (chunk.geometry.pixelSize ?? $0.visibleSize)
                    } ?? false
                    if !sameFormat {
                        await closeActiveTrack(at: chunk.capturedAtMonotonicNanoseconds)
                        do {
                            try openSegment(configuration: configuration, keyframe: chunk)
                        } catch let error as TrailError {
                            return error
                        } catch {
                            return TrailError(
                                code: .hostTransportUnavailable,
                                message: "Could not open the next video segment.",
                                details: [.init(key: "cause", value: error.localizedDescription)]
                            )
                        }
                        if tracksChunkGeometry {
                            recordGeometry(chunk.geometry, atMonotonicNanoseconds: chunk.capturedAtMonotonicNanoseconds)
                        }
                        return nil
                    }
                    activeEpoch = chunk.epoch
                }
                guard let track = activeTrack, activeEpoch == chunk.epoch else { return nil }
                if let error = track.append(
                    payload: chunk.payload,
                    isKeyframe: true,
                    capturedAtMonotonicNanoseconds: chunk.capturedAtMonotonicNanoseconds
                ) {
                    return error
                }
                if tracksChunkGeometry {
                    recordGeometry(chunk.geometry, atMonotonicNanoseconds: chunk.capturedAtMonotonicNanoseconds)
                }
                return nil

            case .delta:
                // A pending configuration with a new epoch waits for its paired keyframe.
                if let pending = pendingConfiguration, pending.epoch == chunk.epoch { return nil }
                guard let track = activeTrack, activeEpoch == chunk.epoch else { return nil }
                return track.append(
                    payload: chunk.payload,
                    isKeyframe: false,
                    capturedAtMonotonicNanoseconds: chunk.capturedAtMonotonicNanoseconds
                )
            }
        }

        func recordGeometry(_ geometry: ScreenGeometry, atMonotonicNanoseconds monotonic: UInt64) {
            guard !finished else { return }
            let turns = uprightQuarterTurns(geometry)
            guard lastGeometry != geometry || lastTurns != turns else { return }
            lastGeometry = geometry
            lastTurns = turns
            timeline.append(ScreenVideoEvent(
                t: timeline.offset(monotonic),
                kind: .geometry,
                geometry: geometry,
                uprightQuarterTurns: turns
            ))
        }

        func finish(at stopNanoseconds: UInt64) async -> ScreenVideoMedia {
            if !finished {
                finished = true
                endedAtMonotonicNanoseconds = stopNanoseconds
                await closeActiveTrack(at: stopNanoseconds)
            }
            let end = endedAtMonotonicNanoseconds ?? stopNanoseconds
            let segments = closedSegments
                .filter { $0.statistics.writtenFrames > 0 }
                .map { closed in
                    ScreenVideoSegment(
                        panel: EncodedScreenVideoRecorder.panelName,
                        file: closed.file,
                        pixelSize: closed.pixelSize,
                        codec: closed.codec.rawValue,
                        startNanoseconds: closed.startNanoseconds,
                        frames: closed.statistics.writtenFrames,
                        skippedFrames: closed.statistics.skippedFrames,
                        byteCount: closed.statistics.writtenBytes
                    )
                }
                .sorted { ($0.startNanoseconds, $0.file) < ($1.startNanoseconds, $1.file) }
            return ScreenVideoMedia(segments: segments, durationNanoseconds: timeline.offset(end))
        }

        private func openSegment(configuration: EncodedScreenChunk, keyframe: EncodedScreenChunk) throws {
            segmentIndex += 1
            let panelDirectory = directory.appendingPathComponent(EncodedScreenVideoRecorder.panelName, isDirectory: true)
            try FileManager.default.createDirectory(at: panelDirectory, withIntermediateDirectories: true)
            let file = "\(EncodedScreenVideoRecorder.panelName)/\(String(format: "%04d", segmentIndex)).mp4"
            let track = try EncodedScreenVideoTrack(
                url: directory.appendingPathComponent(file),
                codec: configuration.codec,
                configurationData: configuration.payload,
                visibleSize: keyframe.geometry.pixelSize ?? configuration.geometry.pixelSize,
                startNanoseconds: timeline.startedAtMonotonicNanoseconds
            )
            let at = timeline.offset(keyframe.capturedAtMonotonicNanoseconds)
            activeTrack = track
            activeEpoch = keyframe.epoch
            activeFile = file
            activeStartNanoseconds = at
            timeline.append(ScreenVideoEvent(
                t: at,
                kind: .segment,
                panel: EncodedScreenVideoRecorder.panelName,
                file: file,
                pixelSize: track.visibleSize
            ))
            if let error = track.append(
                payload: keyframe.payload,
                isKeyframe: true,
                capturedAtMonotonicNanoseconds: keyframe.capturedAtMonotonicNanoseconds
            ) {
                throw error
            }
        }

        private func closeActiveTrack(at stopNanoseconds: UInt64) async {
            guard let track = activeTrack, let file = activeFile else { return }
            let start = activeStartNanoseconds
            activeTrack = nil
            activeEpoch = nil
            activeFile = nil
            let statistics = await track.finish(stopNanoseconds: stopNanoseconds)
            closedSegments.append(ClosedSegment(
                file: file,
                pixelSize: track.visibleSize,
                codec: track.codec,
                startNanoseconds: start,
                statistics: statistics
            ))
        }
    }

    package let timeline: ScreenVideoTimeline

    /// The recording's sound file, present when `start(...)` was asked for `sound` (`ScreenVideoRequest.sound`).
    /// The provider feeds it blocks from its source (`appendPCM` / `appendEncoded`, stamped with
    /// `ScreenAudioHostTime`), or calls `abandon(reason:)` when the source cannot deliver. `stop()` closes it at
    /// the video's end and puts the result in `ScreenVideoMedia.sound`; without it the media says `.off`.
    package let audioSink: ScreenAudioWriter?

    private let subscription: any PlatformScreenStreamSubscription
    private let writer: Writer
    private let clock: any RuntimeClock
    private let onDetach: @Sendable () async -> Void
    private let stopRequested = Mutex(false)
    private let detached = Mutex(false)
    private let termination = Mutex(TerminationState())
    private let tasks = Mutex<(pump: Task<Void, Never>?, geometry: Task<Void, Never>?)>((nil, nil))
    private let stopping = Mutex<Task<ScreenVideoMedia, Never>?>(nil)

    package var unexpectedTermination: (@Sendable () async -> TrailError?)? {
        { [weak self] in
            guard let self else { return nil }
            return await self.awaitTermination()
        }
    }

    private init(
        timeline: ScreenVideoTimeline,
        audioSink: ScreenAudioWriter?,
        subscription: any PlatformScreenStreamSubscription,
        writer: Writer,
        clock: any RuntimeClock,
        onDetach: @escaping @Sendable () async -> Void
    ) {
        self.timeline = timeline
        self.audioSink = audioSink
        self.subscription = subscription
        self.writer = writer
        self.clock = clock
        self.onDetach = onDetach
    }

    /// Waits for the subscription's first synchronization point (configuration + keyframe), opens
    /// the first segment at `t = 0`, and begins recording in the background.
    ///
    /// - Parameters:
    ///   - directory: Empty folder owned by this recording.
    ///   - subscription: Live encoded screen stream subscription (HEVC or H.264, AVCC framing).
    ///   - initialGeometry: Optional geometry overriding the first chunk's geometry on the timeline
    ///     (used by iOS physical so `devicePhysicalOrientation` starts at `t = 0`).
    ///   - geometryUpdates: Optional stream of updated `ScreenGeometry` values (used by iOS physical
    ///     to track orientation changes while recording). When `nil`, chunk geometry changes drive
    ///     timeline `.geometry` events (Android physical).
    ///   - uprightQuarterTurns: Clockwise quarter turns that stand the recorded buffer upright.
    ///   - clock: Runtime monotonic clock (injectable for deterministic tests).
    ///   - sound: Whether to own an `audioSink` (the effective `ScreenVideoRequest.sound`).
    ///   - startupTimeoutNanoseconds: Maximum wait for the first keyframe before failing startup.
    ///   - onDetach: Called once when recording ends (normal stop, failure, or startup failure),
    ///     after `subscription.cancel()`.
    package static func start(
        directory: URL,
        subscription: any PlatformScreenStreamSubscription,
        initialGeometry: ScreenGeometry? = nil,
        geometryUpdates: AsyncStream<ScreenGeometry>? = nil,
        uprightQuarterTurns: @escaping @Sendable (ScreenGeometry) -> Int = { _ in 0 },
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        sound: Bool = false,
        startupTimeoutNanoseconds: UInt64 = defaultStartupTimeoutNanoseconds,
        onDetach: @escaping @Sendable () async -> Void = {}
    ) async throws -> EncodedScreenVideoRecorder {
        let syncPoint: (configuration: EncodedScreenChunk, keyframe: EncodedScreenChunk)
        do {
            syncPoint = try await awaitInitialSyncPoint(
                subscription: subscription,
                clock: clock,
                timeoutNanoseconds: startupTimeoutNanoseconds
            )
        } catch {
            subscription.cancel()
            await onDetach()
            throw error
        }

        let timeline: ScreenVideoTimeline
        let writer: Writer
        do {
            timeline = try ScreenVideoTimeline(
                url: directory.appendingPathComponent(ScreenVideoRequest.timelineFilename),
                startedAtMonotonicNanoseconds: syncPoint.keyframe.capturedAtMonotonicNanoseconds
            )
            writer = Writer(
                directory: directory,
                timeline: timeline,
                clock: clock,
                tracksChunkGeometry: geometryUpdates == nil,
                uprightQuarterTurns: uprightQuarterTurns
            )
            try await writer.openInitial(
                configuration: syncPoint.configuration,
                keyframe: syncPoint.keyframe,
                initialGeometry: initialGeometry ?? syncPoint.keyframe.geometry
            )
        } catch {
            subscription.cancel()
            await onDetach()
            throw error
        }

        let recorder = EncodedScreenVideoRecorder(
            timeline: timeline,
            audioSink: sound ? ScreenAudioWriter(directory: directory, timeline: timeline, clock: clock) : nil,
            subscription: subscription,
            writer: writer,
            clock: clock,
            onDetach: onDetach
        )
        recorder.startBackgroundTasks(geometryUpdates: geometryUpdates)
        return recorder
    }

    package func stop() async -> ScreenVideoMedia {
        let task = stopping.withLock { current -> Task<ScreenVideoMedia, Never> in
            if let current { return current }
            let task = Task { await self.finish() }
            current = task
            return task
        }
        return await task.value
    }

    private func startBackgroundTasks(geometryUpdates: AsyncStream<ScreenGeometry>?) {
        let pump = Task<Void, Never> { [weak self] in
            await self?.runPump()
        }
        let geometry: Task<Void, Never>? = geometryUpdates.map { stream in
            Task<Void, Never> { [weak self] in
                for await updated in stream {
                    guard let self, !Task.isCancelled else { return }
                    await self.writer.recordGeometry(updated, atMonotonicNanoseconds: self.clock.now())
                }
            }
        }
        tasks.withLock { $0 = (pump, geometry) }
    }

    private func runPump() async {
        var unexpectedError: TrailError?
        do {
            while let event = try await subscription.next() {
                guard !stopRequested.withLock({ $0 }) else { break }
                guard case let .chunk(chunk) = event else { continue }
                if let writerError = await writer.handle(chunk) {
                    unexpectedError = writerError
                    break
                }
            }
            if unexpectedError == nil, !stopRequested.withLock({ $0 }) {
                unexpectedError = TrailError(
                    code: .hostTransportUnavailable,
                    message: "The screen stream ended while recording.",
                    retryable: true
                )
            }
        } catch let terminal {
            if !stopRequested.withLock({ $0 }) {
                unexpectedError = terminal.error
            }
        }

        guard let unexpectedError else { return }
        MediaLog.recording.debug(
            "Encoded screen video ended unexpectedly; cause=\(error: unexpectedError)"
        )
        tasks.withLock { $0.geometry }?.cancel()
        subscription.cancel()
        _ = await finishMedia(at: clock.now())
        await detachOnce()
        resolveTermination(unexpectedError)
    }

    private func finish() async -> ScreenVideoMedia {
        stopRequested.withLock { $0 = true }
        let activeTasks = tasks.withLock { current -> (pump: Task<Void, Never>?, geometry: Task<Void, Never>?) in
            defer { current = (nil, nil) }
            return current
        }
        activeTasks.geometry?.cancel()
        subscription.cancel()
        await activeTasks.pump?.value
        await activeTasks.geometry?.value
        let media = await finishMedia(at: clock.now())
        await detachOnce()
        resolveTermination(nil)
        return media
    }

    /// Closes the video and then the sound at the video's own end, so both stop together. Idempotent: both
    /// parts keep their first result.
    private func finishMedia(at stopNanoseconds: UInt64) async -> ScreenVideoMedia {
        let video = await writer.finish(at: stopNanoseconds)
        guard let audioSink else { return video }
        let sound = await audioSink.finish(endingAtOffset: video.durationNanoseconds)
        return ScreenVideoMedia(
            segments: video.segments,
            durationNanoseconds: video.durationNanoseconds,
            sound: sound
        )
    }

    private func detachOnce() async {
        let shouldDetach = detached.withLock { already -> Bool in
            guard !already else { return false }
            already = true
            return true
        }
        if shouldDetach { await onDetach() }
    }

    private func awaitTermination() async -> TrailError? {
        await withCheckedContinuation { continuation in
            let immediate = termination.withLock { state -> (Bool, TrailError?) in
                if state.resolved { return (true, state.error) }
                state.waiters.append(continuation)
                return (false, nil)
            }
            if immediate.0 {
                continuation.resume(returning: immediate.1)
            }
        }
    }

    private func resolveTermination(_ error: TrailError?) {
        let waiters = termination.withLock { state -> [CheckedContinuation<TrailError?, Never>] in
            guard !state.resolved else { return [] }
            state.resolved = true
            state.error = error
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters { waiter.resume(returning: error) }
    }

    /// Reads the subscription until a paired configuration + keyframe arrives, bounded by
    /// `timeoutNanoseconds` on `clock`. Cancelling the caller cancels the wait cleanly.
    private static func awaitInitialSyncPoint(
        subscription: any PlatformScreenStreamSubscription,
        clock: any RuntimeClock,
        timeoutNanoseconds: UInt64
    ) async throws -> (configuration: EncodedScreenChunk, keyframe: EncodedScreenChunk) {
        let (deadline, overflow) = clock.now().addingReportingOverflow(timeoutNanoseconds)
        let effectiveDeadline = overflow ? UInt64.max : deadline

        return try await withThrowingTaskGroup(
            of: (configuration: EncodedScreenChunk, keyframe: EncodedScreenChunk).self
        ) { group in
            group.addTask {
                var latestConfiguration: EncodedScreenChunk?
                do {
                    while let event = try await subscription.next() {
                        guard case let .chunk(chunk) = event else { continue }
                        switch chunk.kind {
                        case .configuration:
                            latestConfiguration = chunk
                        case .keyframe:
                            if let configuration = latestConfiguration, configuration.epoch == chunk.epoch {
                                return (configuration, chunk)
                            }
                        case .delta:
                            continue
                        }
                    }
                } catch let terminal as ScreenStreamTerminal {
                    throw terminal.error
                }
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The screen stream ended before the first video frame arrived.",
                    retryable: true
                )
            }
            group.addTask {
                try await clock.sleep(untilMonotonicNanoseconds: effectiveDeadline)
                // Throw before cancelling the subscription: the reader would otherwise race
                // this error with "stream ended". The group's catch cancels it.
                throw TrailError(
                    code: .timeout,
                    message: "Timed out waiting for the first video frame from the device.",
                    retryable: true,
                    details: [.init(key: "operation", value: "screen-video-start")]
                )
            }
            do {
                guard let result = try await group.next() else {
                    throw TrailError(
                        code: .cancelled,
                        message: "Screen video recording was cancelled before starting."
                    )
                }
                group.cancelAll()
                return result
            } catch {
                subscription.cancel()
                group.cancelAll()
                throw error
            }
        }
    }
}
