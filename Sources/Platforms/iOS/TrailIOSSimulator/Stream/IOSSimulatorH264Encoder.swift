import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import Synchronization
import TrailH264Encoding
import TrailRuntime
import VideoToolbox


struct IOSSimulatorH264EncodedFrame: Sendable, Hashable {
    let epoch: ScreenStreamEpoch
    let sequence: UInt64
    let capturedAtMonotonicNanoseconds: UInt64
    let geometry: ScreenGeometry
    let isKeyframe: Bool
    /// AVCDecoderConfigurationRecord (`avcC`). Present exactly once, on the first IDR of an epoch.
    let decoderConfiguration: Data?
    /// Length-prefixed H.264 NAL units matching `decoderConfiguration` (AVCC, not Annex B).
    let payload: Data
}

enum IOSSimulatorH264EncodingOutcome: Sendable, Hashable {
    case encoded(IOSSimulatorH264EncodedFrame)
    case dropped
    case unchanged
}

protocol IOSSimulatorH264Encoding: Sendable {
    /// Queue-confined to the media queue supplied to the encoder.
    func encode(
        frame: IOSSimulatorFramebuffer,
        geometry: ScreenGeometry,
        epoch: ScreenStreamEpoch,
        sequence: UInt64,
        forceKeyframe: Bool,
        completion: @escaping @Sendable (
            Result<IOSSimulatorH264EncodingOutcome, TrailError>
        ) -> Void
    )

    /// Queue-confined and idempotent. Every accepted encode still completes exactly once.
    func invalidate()
}


final class IOSSimulatorH264Encoder: IOSSimulatorH264Encoding, Sendable {
    /// Safety invariant: the copied buffer is immutable after admission and every access is
    /// confined to `mediaQueue`; comparisons additionally lock it read-only.
    /// TODO(R5-CoreVideo-Sendable): remove this wrapper when CoreVideo annotates CVPixelBuffer.
    private struct StablePixelBuffer: @unchecked Sendable {
        let value: CVPixelBuffer
    }

    /// Safety invariant: the session is only used on `mediaQueue`.
    private struct RotationSession: @unchecked Sendable {
        let value: VTPixelRotationSession
    }

    /// The synchronous work on the media queue before a frame reaches VideoToolbox: comparing it
    /// with the last one and copying it out of the surface SimulatorKit keeps writing to. No
    /// stream metric counted it.
    private struct PreparationCost {
        var frames = 0
        var unchanged = 0
        var compareNanoseconds: UInt64 = 0
        var copyNanoseconds: UInt64 = 0
        var maximumNanoseconds: UInt64 = 0

        static let logEveryFrames = 120
    }

    private func recordPreparation(compare: UInt64, copy: UInt64, unchanged: Bool) {
        let line: PreparationCost? = state.withLock { state in
            state.preparation.frames += 1
            if unchanged { state.preparation.unchanged += 1 }
            state.preparation.compareNanoseconds += compare
            state.preparation.copyNanoseconds += copy
            state.preparation.maximumNanoseconds = max(state.preparation.maximumNanoseconds, compare + copy)
            guard state.preparation.frames >= PreparationCost.logEveryFrames else { return nil }
            defer { state.preparation = PreparationCost() }
            return state.preparation
        }
        guard let line else { return }
        let frames = UInt64(line.frames)
        IOSSimulatorLog.runtime.debug(
            "Stream frame preparation: frames=\(line.frames, privacy: .public) unchanged=\(line.unchanged, privacy: .public) compareUsAvg=\(line.compareNanoseconds / frames / 1_000, privacy: .public) copyUsAvg=\(line.copyNanoseconds / frames / 1_000, privacy: .public) maxUs=\(line.maximumNanoseconds / 1_000, privacy: .public)"
        )
    }

    private struct State {
        let pixelBufferPool: CVPixelBufferPool
        let rotationSession: RotationSession?
        var invalidated = false
        /// What the frames since the last log line cost before VideoToolbox saw them.
        var preparation = PreparationCost()
        var configuredEpochs: Set<ScreenStreamEpoch> = []
        var lastAcceptedPixelBuffer: StablePixelBuffer?
        var presentationFrameIndex: Int64 = 0
    }

    private let mediaQueue: DispatchQueue
    /// Source framebuffer size.
    private let width: Int
    private let height: Int
    /// Clockwise quarter turns applied to each frame; the encoded size follows the turn.
    private let quarterTurns: Int
    private let encodedWidth: Int
    private let encodedHeight: Int
    private let presentationTimeScale: CMTimeScale
    private let metricsRecorder: ScreenStreamProducerMetricsRecorder
    private let compressionSession: any H264CompressionSession
    private let state: Mutex<State>

    init(
        mediaQueue: DispatchQueue,
        width: Int,
        height: Int,
        quarterTurns: Int = 0,
        configuration: H264EncoderConfiguration = .init(),
        metricsRecorder: ScreenStreamProducerMetricsRecorder = .init(),
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        sessionFactory: any H264CompressionSessionFactory =
            VideoToolboxH264CompressionSessionFactory()
    ) throws {
        guard width > 0, height > 0 else {
            throw TrailError(
                code: .invalidArgument,
                message: "An H.264 encoder requires positive pixel dimensions."
            )
        }
        let turns = ((quarterTurns % 4) + 4) % 4
        self.mediaQueue = mediaQueue
        self.width = width
        self.height = height
        self.quarterTurns = turns
        encodedWidth = turns % 2 == 1 ? height : width
        encodedHeight = turns % 2 == 1 ? width : height
        presentationTimeScale = CMTimeScale(configuration.targetFrameRate)
        self.metricsRecorder = metricsRecorder
        let pixelBufferPool = try Self.makePixelBufferPool(
            width: encodedWidth,
            height: encodedHeight
        )
        let rotationSession = try turns == 0 ? nil : Self.makeRotationSession(quarterTurns: turns)
        compressionSession = try sessionFactory.makeSession(
            width: encodedWidth,
            height: encodedHeight,
            configuration: configuration,
            mediaQueue: mediaQueue,
            metricsRecorder: metricsRecorder,
            clock: clock
        )
        state = Mutex(State(
            pixelBufferPool: pixelBufferPool,
            rotationSession: rotationSession.map(RotationSession.init)
        ))
    }

    func encode(
        frame: IOSSimulatorFramebuffer,
        geometry: ScreenGeometry,
        epoch: ScreenStreamEpoch,
        sequence: UInt64,
        forceKeyframe: Bool,
        completion: @escaping @Sendable (
            Result<IOSSimulatorH264EncodingOutcome, TrailError>
        ) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        guard !state.withLock({ $0.invalidated }) else {
            completion(.failure(TrailError(
                code: .cancelled,
                message: "The iOS Simulator H.264 encoder is closed."
            )))
            return
        }
        guard sequence > 0 else {
            completion(.failure(TrailError(
                code: .invalidArgument,
                message: "An encoded screen frame sequence must be positive."
            )))
            return
        }
        guard frame.width == width, frame.height == height else {
            completion(.failure(TrailError(
                code: .deviceChanged,
                message: "The iOS Simulator framebuffer geometry changed during an encode epoch.",
                retryable: true,
                details: [
                    .init(key: "expected", value: "\(width)x\(height)"),
                    .init(key: "actual", value: "\(frame.width)x\(frame.height)"),
                ]
            )))
            return
        }

        let preparationStarted = DispatchTime.now().uptimeNanoseconds
        if quarterTurns == 0, !forceKeyframe,
           let baseline = state.withLock({ $0.lastAcceptedPixelBuffer })
        {
            do {
                if try hasIdenticalContent(frame, to: baseline.value) {
                    recordPreparation(
                        compare: DispatchTime.now().uptimeNanoseconds - preparationStarted,
                        copy: 0,
                        unchanged: true
                    )
                    completion(.success(.unchanged))
                    return
                }
            } catch let error as TrailError {
                completion(.failure(error))
                return
            } catch {
                completion(.failure(TrailError(
                    code: .hostTransportUnavailable,
                    message: "The iOS Simulator framebuffer could not be compared before encoding.",
                    retryable: true
                )))
                return
            }
        }

        let compared = DispatchTime.now().uptimeNanoseconds
        let stablePixelBuffer: CVPixelBuffer
        do {
            stablePixelBuffer = try copyStablePixelBuffer(from: frame, epoch: epoch)
            recordPreparation(
                compare: compared - preparationStarted,
                copy: DispatchTime.now().uptimeNanoseconds - compared,
                unchanged: false
            )
        } catch let error as TrailError {
            completion(.failure(error))
            return
        } catch {
            completion(.failure(TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator framebuffer could not be copied before encoding.",
                retryable: true
            )))
            return
        }
        // A turned frame is compared after the turn: the baseline holds the turned copy.
        if quarterTurns != 0, !forceKeyframe,
           let baseline = state.withLock({ $0.lastAcceptedPixelBuffer })
        {
            do {
                if try Self.hasIdenticalContent(stablePixelBuffer, to: baseline.value) {
                    completion(.success(.unchanged))
                    return
                }
            } catch let error as TrailError {
                completion(.failure(error))
                return
            } catch {
                completion(.failure(TrailError(
                    code: .hostTransportUnavailable,
                    message: "The turned iOS Simulator frame could not be compared before encoding.",
                    retryable: true
                )))
                return
            }
        }

        let presentationTime = state.withLock { state -> CMTime? in
            guard state.presentationFrameIndex < Int64.max else { return nil }
            state.presentationFrameIndex += 1
            state.lastAcceptedPixelBuffer = StablePixelBuffer(value: stablePixelBuffer)
            return CMTime(
                value: state.presentationFrameIndex,
                timescale: presentationTimeScale
            )
        }
        guard let presentationTime else {
            completion(.failure(TrailError(
                code: .hostTransportUnavailable,
                message: "The H.264 presentation timeline exhausted its sequence space."
            )))
            return
        }
        compressionSession.encode(
            pixelBuffer: stablePixelBuffer,
            presentationTime: presentationTime,
            epochRawValue: epoch.rawValue,
            forceKeyframe: forceKeyframe
        ) { [self] result in
            switch result {
            case let .failure(error):
                completion(.failure(error))
            case .success(.dropped):
                metricsRecorder.recordProducerDroppedFrame(epoch: epoch)
                completion(.success(.dropped))
            case let .success(.encoded(output)):
                guard !output.payload.isEmpty,
                      output.payload.count <= ScreenStreamLimits.maximumPayloadBytes
                else {
                    completion(.failure(TrailError(
                        code: .hostTransportUnavailable,
                        message: "VideoToolbox produced an empty or oversized H.264 access unit.",
                        details: [
                            .init(key: "bytes", value: String(output.payload.count)),
                            .init(
                                key: "maximumBytes",
                                value: String(ScreenStreamLimits.maximumPayloadBytes)
                            ),
                        ]
                    )))
                    return
                }
                if forceKeyframe, !output.isKeyframe {
                    completion(.failure(TrailError(
                        code: .hostTransportUnavailable,
                        message: "VideoToolbox did not honor the forced H.264 IDR request.",
                        retryable: true
                    )))
                    return
                }

                let decoderConfiguration: Data?
                if output.isKeyframe {
                    decoderConfiguration = state.withLock { state in
                        guard !state.invalidated,
                              !state.configuredEpochs.contains(epoch),
                              let configuration = output.decoderConfiguration,
                              !configuration.isEmpty
                        else {
                            return nil
                        }
                        state.configuredEpochs.insert(epoch)
                        return configuration
                    }
                    if !state.withLock({ $0.configuredEpochs.contains(epoch) }) {
                        completion(.failure(TrailError(
                            code: .hostTransportUnavailable,
                            message: "The first H.264 IDR of an epoch did not contain avcC configuration."
                        )))
                        return
                    }
                } else {
                    decoderConfiguration = nil
                }

                completion(.success(.encoded(IOSSimulatorH264EncodedFrame(
                    epoch: epoch,
                    sequence: sequence,
                    capturedAtMonotonicNanoseconds: frame.capturedAtMonotonicNanoseconds,
                    geometry: geometry,
                    isKeyframe: output.isKeyframe,
                    decoderConfiguration: decoderConfiguration,
                    payload: output.payload
                ))))
            }
        }
    }

    func invalidate() {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let shouldInvalidate = state.withLock { state -> Bool in
            guard !state.invalidated else { return false }
            state.invalidated = true
            state.configuredEpochs.removeAll()
            state.lastAcceptedPixelBuffer = nil
            return true
        }
        if shouldInvalidate {
            if let rotationSession = state.withLock({ $0.rotationSession }) {
                VTPixelRotationSessionInvalidate(rotationSession.value)
            }
            compressionSession.invalidate()
        }
    }

    private static func makePixelBufferPool(width: Int, height: Int) throws -> CVPixelBufferPool {
        var pool: CVPixelBufferPool?
        let poolAttributes: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 3,
        ]
        let pixelAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferBytesPerRowAlignmentKey: width * 4,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttributes as CFDictionary,
            pixelAttributes as CFDictionary,
            &pool
        )
        guard status == kCVReturnSuccess, let pool else {
            throw Self.pixelBufferError(
                "A stable H.264 pixel-buffer pool could not be created.",
                status: status
            )
        }
        return pool
    }

    private func hasIdenticalContent(
        _ frame: IOSSimulatorFramebuffer,
        to baseline: CVPixelBuffer
    ) throws -> Bool {
        guard IOSurfaceGetPixelFormat(frame.surface) == kCVPixelFormatType_32BGRA,
              IOSurfaceGetBytesPerElement(frame.surface) >= 4,
              CVPixelBufferGetPixelFormatType(baseline) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(baseline) == width,
              CVPixelBufferGetHeight(baseline) == height
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator framebuffer is not a supported BGRA surface."
            )
        }

        let comparedBytesPerRowResult = width.multipliedReportingOverflow(by: 4)
        guard !comparedBytesPerRowResult.overflow else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The native H.264 pixel-comparison row size overflowed."
            )
        }
        let comparedBytesPerRow = comparedBytesPerRowResult.partialValue
        let sourceBytesPerRow = IOSurfaceGetBytesPerRow(frame.surface)
        let baselineBytesPerRow = CVPixelBufferGetBytesPerRow(baseline)
        guard sourceBytesPerRow >= comparedBytesPerRow,
              baselineBytesPerRow >= comparedBytesPerRow
        else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The H.264 pixel-comparison row stride is smaller than the native frame."
            )
        }

        var surfaceSeed: UInt32 = 0
        guard IOSurfaceLock(frame.surface, .readOnly, &surfaceSeed) == kIOReturnSuccess else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator framebuffer could not be locked for comparison.",
                retryable: true
            )
        }
        defer { IOSurfaceUnlock(frame.surface, .readOnly, &surfaceSeed) }

        let baselineStatus = CVPixelBufferLockBaseAddress(baseline, .readOnly)
        guard baselineStatus == kCVReturnSuccess else {
            throw Self.pixelBufferError(
                "The stable H.264 comparison buffer could not be locked.",
                status: baselineStatus
            )
        }
        defer { CVPixelBufferUnlockBaseAddress(baseline, .readOnly) }

        let sourceBase = IOSurfaceGetBaseAddress(frame.surface)
        guard let baselineBase = CVPixelBufferGetBaseAddress(baseline) else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The stable H.264 comparison buffer has no accessible storage.",
                retryable: true
            )
        }
        for row in 0 ..< height {
            if memcmp(
                sourceBase.advanced(by: row * sourceBytesPerRow),
                baselineBase.advanced(by: row * baselineBytesPerRow),
                comparedBytesPerRow
            ) != 0 {
                return false
            }
        }
        return true
    }

    private static func makeRotationSession(quarterTurns: Int) throws -> VTPixelRotationSession {
        var session: VTPixelRotationSession?
        let status = VTPixelRotationSessionCreate(kCFAllocatorDefault, &session)
        guard status == noErr, let session else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "A pixel rotation session for the screen stream could not be created.",
                details: [.init(key: "osStatus", value: String(status))]
            )
        }
        let rotation: CFString = switch quarterTurns {
        case 1: kVTRotation_CW90
        case 2: kVTRotation_180
        default: kVTRotation_CCW90
        }
        let propertyStatus = VTSessionSetProperty(
            session,
            key: kVTPixelRotationPropertyKey_Rotation,
            value: rotation
        )
        guard propertyStatus == noErr else {
            VTPixelRotationSessionInvalidate(session)
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The screen stream's pixel rotation could not be configured.",
                details: [.init(key: "osStatus", value: String(propertyStatus))]
            )
        }
        return session
    }

    /// Byte-compares two stable buffers of the same shape.
    private static func hasIdenticalContent(_ lhs: CVPixelBuffer, to rhs: CVPixelBuffer) throws -> Bool {
        let width = CVPixelBufferGetWidth(lhs)
        let height = CVPixelBufferGetHeight(lhs)
        guard width == CVPixelBufferGetWidth(rhs), height == CVPixelBufferGetHeight(rhs) else {
            return false
        }
        let lhsStatus = CVPixelBufferLockBaseAddress(lhs, .readOnly)
        guard lhsStatus == kCVReturnSuccess else {
            throw pixelBufferError("The turned H.264 frame could not be locked.", status: lhsStatus)
        }
        defer { CVPixelBufferUnlockBaseAddress(lhs, .readOnly) }
        let rhsStatus = CVPixelBufferLockBaseAddress(rhs, .readOnly)
        guard rhsStatus == kCVReturnSuccess else {
            throw pixelBufferError("The stable H.264 comparison buffer could not be locked.", status: rhsStatus)
        }
        defer { CVPixelBufferUnlockBaseAddress(rhs, .readOnly) }
        guard let lhsBase = CVPixelBufferGetBaseAddress(lhs),
              let rhsBase = CVPixelBufferGetBaseAddress(rhs)
        else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The stable H.264 comparison buffers have no accessible storage.",
                retryable: true
            )
        }
        let lhsBytesPerRow = CVPixelBufferGetBytesPerRow(lhs)
        let rhsBytesPerRow = CVPixelBufferGetBytesPerRow(rhs)
        let comparedBytesPerRow = width * 4
        for row in 0 ..< height {
            if memcmp(
                lhsBase.advanced(by: row * lhsBytesPerRow),
                rhsBase.advanced(by: row * rhsBytesPerRow),
                comparedBytesPerRow
            ) != 0 {
                return false
            }
        }
        return true
    }

    /// Turns the frame into a stable pool buffer of the encoded (upright) shape.
    private func rotateStablePixelBuffer(
        from frame: IOSSimulatorFramebuffer,
        into destination: CVPixelBuffer,
        session: VTPixelRotationSession,
        epoch: ScreenStreamEpoch
    ) throws -> CVPixelBuffer {
        var unmanagedSource: Unmanaged<CVPixelBuffer>?
        let wrapStatus = CVPixelBufferCreateWithIOSurface(
            kCFAllocatorDefault,
            frame.surface,
            nil,
            &unmanagedSource
        )
        guard wrapStatus == kCVReturnSuccess, let source = unmanagedSource?.takeRetainedValue() else {
            throw Self.pixelBufferError(
                "The iOS Simulator framebuffer could not be wrapped for rotation.",
                status: wrapStatus
            )
        }
        let rotateStatus = VTPixelRotationSessionRotateImage(session, source, destination)
        guard rotateStatus == noErr else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator framebuffer could not be turned upright.",
                retryable: true,
                details: [.init(key: "osStatus", value: String(rotateStatus))]
            )
        }
        metricsRecorder.recordStablePixelCopy(
            epoch: epoch,
            byteCount: encodedWidth * encodedHeight * 4
        )
        return destination
    }

    private func copyStablePixelBuffer(
        from frame: IOSSimulatorFramebuffer,
        epoch: ScreenStreamEpoch
    ) throws -> CVPixelBuffer {
        guard IOSurfaceGetPixelFormat(frame.surface) == kCVPixelFormatType_32BGRA,
              IOSurfaceGetBytesPerElement(frame.surface) >= 4
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator framebuffer is not a supported BGRA surface."
            )
        }

        var destination: CVPixelBuffer?
        let (pixelBufferPool, rotationSession) = state.withLock { ($0.pixelBufferPool, $0.rotationSession) }
        let allocationStatus = CVPixelBufferPoolCreatePixelBuffer(
            kCFAllocatorDefault,
            pixelBufferPool,
            &destination
        )
        guard allocationStatus == kCVReturnSuccess, let destination else {
            throw Self.pixelBufferError(
                "A stable H.264 pixel buffer could not be allocated.",
                status: allocationStatus
            )
        }
        if let rotationSession {
            return try rotateStablePixelBuffer(
                from: frame,
                into: destination,
                session: rotationSession.value,
                epoch: epoch
            )
        }

        var surfaceSeed: UInt32 = 0
        guard IOSurfaceLock(frame.surface, .readOnly, &surfaceSeed) == kIOReturnSuccess else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator framebuffer could not be locked for H.264 encoding.",
                retryable: true
            )
        }
        defer { IOSurfaceUnlock(frame.surface, .readOnly, &surfaceSeed) }

        let destinationStatus = CVPixelBufferLockBaseAddress(destination, [])
        guard destinationStatus == kCVReturnSuccess else {
            throw Self.pixelBufferError(
                "The stable H.264 pixel buffer could not be locked.",
                status: destinationStatus
            )
        }
        defer { CVPixelBufferUnlockBaseAddress(destination, []) }

        let sourceBase = IOSurfaceGetBaseAddress(frame.surface)
        guard let destinationBase = CVPixelBufferGetBaseAddress(destination) else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The H.264 pixel copy has no accessible storage.",
                retryable: true
            )
        }
        let sourceBytesPerRow = IOSurfaceGetBytesPerRow(frame.surface)
        let destinationBytesPerRow = CVPixelBufferGetBytesPerRow(destination)
        let copiedBytesPerRowResult = width.multipliedReportingOverflow(by: 4)
        guard !copiedBytesPerRowResult.overflow else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The native H.264 pixel-copy row size overflowed."
            )
        }
        let copiedBytesPerRow = copiedBytesPerRowResult.partialValue
        guard sourceBytesPerRow >= copiedBytesPerRow,
              destinationBytesPerRow >= copiedBytesPerRow
        else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The H.264 pixel-copy row stride is smaller than the native frame."
            )
        }
        for row in 0 ..< height {
            memcpy(
                destinationBase.advanced(by: row * destinationBytesPerRow),
                sourceBase.advanced(by: row * sourceBytesPerRow),
                copiedBytesPerRow
            )
        }
        let copiedByteCount = copiedBytesPerRow.multipliedReportingOverflow(by: height)
        guard !copiedByteCount.overflow else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The native H.264 pixel-copy size overflowed."
            )
        }
        metricsRecorder.recordStablePixelCopy(
            epoch: epoch,
            byteCount: copiedByteCount.partialValue
        )
        return destination
    }

    private static func pixelBufferError(_ message: String, status: CVReturn) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: message,
            retryable: true,
            details: [.init(key: "cvReturn", value: String(status))]
        )
    }
}
