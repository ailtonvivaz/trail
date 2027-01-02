import TrailLogging
import Foundation
import TrailClient
import TrailMedia

public enum ScreenStreamPipelineEvent: Sendable {
    case opened(MirrorStreamOpened)
    case configured(
        epoch: UInt64,
        geometry: MirrorStreamGeometry,
        displayTargetGeneration: UInt64
    )
    case ready(
        epoch: UInt64,
        geometry: MirrorStreamGeometry,
        displayTargetGeneration: UInt64
    )
    case sample(VideoSampleBufferBox, displayTargetGeneration: UInt64)
    /// A decoded frame of a multi-panel device's other panel (native buffer layout) while it
    /// draws during a fold. Only while the pipeline decodes.
    case companionFrame(VideoSampleBufferBox)
    case statistics(MirrorStreamMetrics)
    /// A touch someone else dispatched on the device, to draw on the mirrors.
    case touch(ScreenTouch)
    case reconnecting(attempt: Int)
    case closed
}

public enum ScreenStreamSampleDisposition: Equatable, Sendable {
    case accepted
    case backpressured
    case targetUnavailable
    case rendererFailed
}

public actor ScreenStreamPipeline {
    public init() {}

    public typealias EventHandler = @Sendable (
        ScreenStreamPipelineEvent
    ) async -> ScreenStreamSampleDisposition

    private let assembler = VideoSampleBufferAssembler()
    private let decoder = VideoFrameDecoder()
    /// Decode here (instead of in the display layer) so a pixel consumer shares the image.
    private var decodesFrames = false
    private var reportedDecodeFailure = false
    private var gate = H264DecodeGate()
    private var activeStream: ScreenStream?
    private var maximumFramesPerSecond: Int?
    private var keyframeRequestOutstanding = false
    /// When the outstanding request went out. An IDR can be lost (answered before a restarted
    /// device's new configuration, or while the target changed), and every delta is dropped
    /// until one arrives: past this wait the request is asked again, so the mirror never stalls
    /// on "Connecting…" (for instance after a restart).
    private var keyframeRequestedAt: ContinuousClock.Instant?
    private static let keyframeRequestPatience: Duration = .seconds(1)
    private var displayTargetGeneration: UInt64 = 0
    private var synchronizationRetryTask: Task<Void, Never>?
    /// The companion panel's own sequence: best effort, so it never asks for keyframes; it
    /// resumes at the producer's next one.
    private let companionAssembler = VideoSampleBufferAssembler()
    private let companionDecoder = VideoFrameDecoder()
    /// Decodes a keyframe's image when the display layer decodes the rest: the display shows it
    /// in the same Core Animation transaction as the epoch's new size and turn
    /// (`VideoDisplayBridge.presentEpoch`), so the picture and its geometry change together.
    private let keyframeDecoder = VideoFrameDecoder()
    /// Only the first keyframe after a configuration opens an epoch's picture; later keyframes
    /// of the epoch go to the display layer without the extra decode.
    private var decodesNextKeyframeImage = false
    private var companionGate = H264DecodeGate()

    public func consume(
        deviceID: String,
        service: any MirrorStreamOpening,
        onEvent: @escaping EventHandler
    ) async throws {
        let stream = try await service.openScreenStream(deviceID: deviceID)
        activeStream = stream
        assembler.reset()
        decoder.reset()
        gate.reset()
        keyframeRequestOutstanding = false
        cancelSynchronizationRetry()

        do {
            for try await event in stream.events {
                try Task.checkCancellation()
                switch event {
                case let .opened(opened):
                    assembler.reset()
                    decoder.reset()
                    gate.reset()
                    resetCompanion()
                    keyframeRequestOutstanding = false
                    cancelSynchronizationRetry()
                    // A new connection starts at every picture.
                    if maximumFramesPerSecond != nil { await sendRate(to: stream) }
                    _ = await onEvent(.opened(MirrorStreamOpened(
                        streamID: opened.streamID,
                        sessionID: opened.sessionID,
                        generation: opened.generation,
                        reconnected: opened.reconnected
                    )))
                case let .ready(ready):
                    let geometry = MirrorStreamGeometry(
                        width: ready.geometry.width,
                        height: ready.geometry.height,
                        contentRotation: ready.geometry.contentRotation.flatMap(ScreenContentRotation.init(rawValue:))
                    )
                    _ = await onEvent(.ready(
                        epoch: ready.epoch.rawValue,
                        geometry: geometry,
                        displayTargetGeneration: displayTargetGeneration
                    ))
                case let .chunk(chunk):
                    try await handle(chunk: chunk, stream: stream, onEvent: onEvent)
                case let .companion(chunk):
                    await handleCompanion(chunk: chunk, onEvent: onEvent)
                case let .statistics(statistics):
                    _ = await onEvent(.statistics(MirrorStreamMetrics(
                        encodedFrames: statistics.producer.encodedFrameCount,
                        droppedFrames: statistics.producer.producerDroppedFrameCount
                            + statistics.subscriber.droppedFrameCount,
                        encodedBytes: statistics.producer.encodedByteCount
                    )))
                case let .touch(touch):
                    _ = await onEvent(.touch(touch))
                case let .reconnecting(reconnect):
                    assembler.reset()
                    decoder.reset()
                    gate.reset()
                    resetCompanion()
                    keyframeRequestOutstanding = false
                    cancelSynchronizationRetry()
                    _ = await onEvent(.reconnecting(attempt: reconnect.attempt))
                case .closed:
                    _ = await onEvent(.closed)
                }
            }
        } catch {
            cancelSynchronizationRetry()
            await close(stream, context: "stream consumer failure")
            activeStream = nil
            throw error
        }
        cancelSynchronizationRetry()
        await close(stream, context: "stream consumer terminal")
        activeStream = nil
    }

    /// The most pictures per second worth receiving; nil is every picture. Kept across reconnects.
    public func setMaximumFramesPerSecond(_ maximum: Int?) async {
        guard maximumFramesPerSecond != maximum else { return }
        maximumFramesPerSecond = maximum
        if let activeStream { await sendRate(to: activeStream) }
    }

    private func sendRate(to stream: ScreenStream) async {
        do {
            try await stream.setRate(maximumFramesPerSecond: maximumFramesPerSecond)
        } catch {
            MirrorLog.stream.debug("Stream rate not sent \(error: error)")
        }
    }

    public func stop() async {
        cancelSynchronizationRetry()
        if let activeStream {
            await close(activeStream, context: "stream stop")
        }
        self.activeStream = nil
        assembler.reset()
        decoder.reset()
        gate.reset()
        resetCompanion()
        keyframeRequestOutstanding = false
    }

    /// A replacement `AVSampleBufferDisplayLayer` has no decoder state, even while the wire
    /// stream remains configured. Fence old in-flight samples and ask the existing stream for a
    /// fresh decoder configuration + IDR synchronization point.
    public func displayTargetChanged(generation: UInt64) async {
        guard generation > displayTargetGeneration else { return }
        displayTargetGeneration = generation
        assembler.reset()
        decoder.reset()
        gate.reset()
        keyframeRequestOutstanding = false
        cancelSynchronizationRetry()
        guard let activeStream else {
            MirrorLog.stream.debug(
                "Display target changed before stream open generation=\(generation, privacy: .public)"
            )
            return
        }
        MirrorLog.stream.info(
            "Requesting stream synchronization for display target generation=\(generation, privacy: .public)"
        )
        await requestKeyframeIfNeeded(activeStream)
    }

    /// Asks the open stream for a fresh IDR although nothing failed here: the device knows its
    /// picture changed in a way the deltas do not carry (a secure window went away). A request
    /// still outstanding is retired, since it may have been answered while the picture was black.
    public func resynchronize(reason: String) async {
        guard let activeStream else { return }
        MirrorLog.stream.info("Requesting stream synchronization reason=\(reason, privacy: .private)")
        keyframeRequestOutstanding = false
        await requestKeyframeIfNeeded(activeStream)
    }

    /// Switches between display-layer decoding and pipeline decoding. The decoder must start
    /// from an IDR, so a change resynchronizes the stream.
    public func setDecodesFrames(_ enabled: Bool) async {
        guard decodesFrames != enabled else { return }
        decodesFrames = enabled
        reportedDecodeFailure = false
        assembler.reset()
        decoder.reset()
        gate.reset()
        keyframeRequestOutstanding = false
        cancelSynchronizationRetry()
        MirrorLog.stream.info(
            "Stream pipeline decoding changed enabled=\(enabled, privacy: .public)"
        )
        guard let activeStream else { return }
        await requestKeyframeIfNeeded(activeStream)
    }

    public func sendPointer(_ event: ScreenPointerEvent) async throws {
        guard let activeStream else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The screen stream is not active.",
                retryable: true
            )
        }
        try await activeStream.sendPointer(event)
    }

    public func sendCommand(_ command: ScreenStreamCommand) async throws {
        guard let activeStream else {
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The screen stream is not active.",
                retryable: true
            )
        }
        try await activeStream.sendCommand(command)
    }

    private func handle(
        chunk: EncodedScreenChunk,
        stream: ScreenStream,
        onEvent: @escaping EventHandler
    ) async throws {
        let kind: H264ChunkKind = switch chunk.kind {
        case .configuration: .configuration
        case .keyframe: .keyframe
        case .delta: .delta
        }
        let decision = gate.receive(kind: kind, epoch: chunk.epoch.rawValue)
        let geometry = MirrorStreamGeometry(
            width: chunk.geometry.width,
            height: chunk.geometry.height,
            contentRotation: chunk.geometry.contentRotation.flatMap(ScreenContentRotation.init(rawValue:))
        )
        switch decision {
        case .configure:
            try assembler.configure(
                with: chunk.payload,
                codec: chunk.codec,
                visibleSize: CGSize(width: chunk.geometry.width, height: chunk.geometry.height)
            )
            decodesNextKeyframeImage = true
            _ = await onEvent(.configured(
                epoch: chunk.epoch.rawValue,
                geometry: geometry,
                displayTargetGeneration: displayTargetGeneration
            ))
        case .renderKeyframe:
            guard var sample = try displaySample(for: chunk) else {
                gate.renderRejected()
                await requestKeyframeIfNeeded(stream)
                return
            }
            if decodesNextKeyframeImage {
                sample = withKeyframeImage(sample)
            }
            let disposition = await onEvent(.sample(
                sample,
                displayTargetGeneration: displayTargetGeneration
            ))
            switch disposition {
            case .accepted:
                decodesNextKeyframeImage = false
                keyframeRequestOutstanding = false
                cancelSynchronizationRetry()
                _ = await onEvent(.ready(
                    epoch: chunk.epoch.rawValue,
                    geometry: geometry,
                    displayTargetGeneration: displayTargetGeneration
                ))
            case .backpressured:
                gate.renderRejected()
                scheduleSynchronizationRetry(
                    generation: displayTargetGeneration,
                    epoch: chunk.epoch.rawValue
                )
            case .targetUnavailable, .rendererFailed:
                gate.renderRejected()
            }
        case .renderDelta:
            guard let sample = try displaySample(for: chunk) else {
                gate.renderRejected()
                await requestKeyframeIfNeeded(stream)
                return
            }
            let disposition = await onEvent(.sample(
                sample,
                displayTargetGeneration: displayTargetGeneration
            ))
            switch disposition {
            case .accepted:
                break
            case .backpressured:
                gate.renderRejected()
                scheduleSynchronizationRetry(
                    generation: displayTargetGeneration,
                    epoch: chunk.epoch.rawValue
                )
            case .targetUnavailable, .rendererFailed:
                gate.renderRejected()
            }
        case .dropUntilKeyframe:
            await requestKeyframeIfNeeded(stream)
        }
    }

    private func handleCompanion(
        chunk: EncodedScreenChunk,
        onEvent: @escaping EventHandler
    ) async {
        guard decodesFrames else { return }
        let kind: H264ChunkKind = switch chunk.kind {
        case .configuration: .configuration
        case .keyframe: .keyframe
        case .delta: .delta
        }
        switch companionGate.receive(kind: kind, epoch: chunk.epoch.rawValue) {
        case .configure:
            do {
                try companionAssembler.configure(with: chunk.payload, codec: chunk.codec)
            } catch {
                MirrorLog.stream.debug(
                    "Companion configuration rejected error=\(error: error)"
                )
                companionGate.reset()
            }
        case .renderKeyframe, .renderDelta:
            do {
                let compressed = try companionAssembler.makeSampleBuffer(
                    payload: chunk.payload,
                    capturedAtNanoseconds: chunk.capturedAtMonotonicNanoseconds
                )
                _ = await onEvent(.companionFrame(try companionDecoder.decode(compressed)))
            } catch {
                MirrorLog.stream.debug(
                    "Companion frame decode failed error=\(error: error)"
                )
                companionDecoder.reset()
                companionGate.renderRejected()
            }
        case .dropUntilKeyframe:
            break
        }
    }

    private func resetCompanion() {
        companionAssembler.reset()
        companionDecoder.reset()
        companionGate.reset()
    }

    /// The compressed sample, or its decoded image when the pipeline decodes. A decode failure
    /// drops the frame and asks for a fresh IDR instead of feeding a broken reference chain.
    private func displaySample(for chunk: EncodedScreenChunk) throws -> VideoSampleBufferBox? {
        let compressed = try assembler.makeSampleBuffer(
            payload: chunk.payload,
            capturedAtNanoseconds: chunk.capturedAtMonotonicNanoseconds
        )
        guard decodesFrames else { return compressed }
        do {
            let decoded = try decoder.decode(compressed)
            reportedDecodeFailure = false
            return decoded
        } catch {
            decoder.reset()
            if !reportedDecodeFailure {
                reportedDecodeFailure = true
                MirrorLog.stream.error(
                    "Stream frame decode failed error=\(error: error)"
                )
            }
            return nil
        }
    }

    /// The keyframe with its decoded image. An IDR decodes on its own, so a fresh session per
    /// keyframe keeps no reference chain. A decode failure leaves the keyframe as it is: the
    /// display then shows it when its layer does (logged).
    private func withKeyframeImage(_ sample: VideoSampleBufferBox) -> VideoSampleBufferBox {
        guard sample.pixelBuffer == nil else { return sample }
        keyframeDecoder.reset()
        do {
            let decoded = try keyframeDecoder.decode(sample)
            return VideoSampleBufferBox(sample.sampleBuffer, pixelBuffer: decoded.pixelBuffer)
        } catch {
            MirrorLog.stream.debug("Keyframe image decode failed \(error: error)")
            return sample
        }
    }

    private func requestKeyframeIfNeeded(_ stream: ScreenStream) async {
        if keyframeRequestOutstanding {
            guard let requestedAt = keyframeRequestedAt,
                  requestedAt.duration(to: .now) >= Self.keyframeRequestPatience
            else { return }
            MirrorLog.stream.info("Keyframe request unanswered; asking again")
        }
        keyframeRequestOutstanding = true
        keyframeRequestedAt = .now
        do {
            try await stream.requestKeyframe()
        } catch is CancellationError {
            MirrorLog.stream.debug("Keyframe request cancelled")
        } catch {
            MirrorLog.stream.error("Keyframe request failed \(error: error)")
            keyframeRequestOutstanding = false
        }
    }

    private func scheduleSynchronizationRetry(generation: UInt64, epoch: UInt64) {
        guard synchronizationRetryTask == nil else { return }
        synchronizationRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return
            }
            await self?.retrySynchronization(generation: generation, epoch: epoch)
        }
    }

    private func retrySynchronization(generation: UInt64, epoch: UInt64) async {
        synchronizationRetryTask = nil
        guard generation == displayTargetGeneration,
              gate.epoch == epoch,
              gate.awaitingKeyframe,
              let activeStream
        else { return }

        // The previous synchronization point reached this target but the renderer was temporarily
        // unable to accept it. Retire that fulfilled request only when the coalesced retry fires;
        // repeated configuration/delta chunks cannot create a request storm in the meantime.
        keyframeRequestOutstanding = false
        await requestKeyframeIfNeeded(activeStream)
    }

    private func cancelSynchronizationRetry() {
        synchronizationRetryTask?.cancel()
        synchronizationRetryTask = nil
    }

    private func close(_ stream: ScreenStream, context: String) async {
        do {
            try await stream.close()
        } catch is CancellationError {
            MirrorLog.stream.debug("Stream close cancelled context=\(context, privacy: .private)")
        } catch {
            MirrorLog.stream.debug("Stream close failed context=\(context, privacy: .private) \(error: error)")
        }
    }
}
