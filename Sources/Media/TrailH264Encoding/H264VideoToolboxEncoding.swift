import CoreMedia
import CoreVideo
import Foundation
import TrailLogging
import Synchronization
import TrailRuntime
import VideoToolbox

/// Hardware H.264 through VideoToolbox, shared by every Trail screen stream that encodes on the Mac
/// (iOS Simulator framebuffer, Android Emulator gRPC frames): session configuration (low-latency
/// rate control with a compatible fallback), exactly-once completion of every accepted frame, and
/// AVCC payloads with the `avcC` record a WebCodecs decoder takes.

enum H264EncodingLog {
    static let runtime = TrailLogger(.media, "h264-encoding")
}

package struct H264EncoderConfiguration: Sendable, Hashable {
    package let targetFrameRate: Int
    package let averageBitRate: Int
    package let maximumKeyFrameInterval: Int

    package init(
        targetFrameRate: Int = 60,
        averageBitRate: Int = 6_000_000,
        maximumKeyFrameInterval: Int = 600
    ) {
        precondition(targetFrameRate > 0 && targetFrameRate <= Int(Int32.max))
        precondition(averageBitRate > 0)
        precondition(maximumKeyFrameInterval > 0)
        self.targetFrameRate = targetFrameRate
        self.averageBitRate = averageBitRate
        self.maximumKeyFrameInterval = maximumKeyFrameInterval
    }

    package var frameDuration: CMTime {
        CMTime(value: 1, timescale: Int32(targetFrameRate))
    }
}

package struct H264CompressionOutput: Sendable, Hashable {
    package let isKeyframe: Bool
    package let decoderConfiguration: Data?
    package let payload: Data

    package init(isKeyframe: Bool, decoderConfiguration: Data?, payload: Data) {
        self.isKeyframe = isKeyframe
        self.decoderConfiguration = decoderConfiguration
        self.payload = payload
    }
}

package enum H264CompressionOutcome: Sendable, Hashable {
    case encoded(H264CompressionOutput)
    case dropped
}

package protocol H264CompressionSession: Sendable {
    /// The implementation must invoke completion exactly once on its configured media queue.
    func encode(
        pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        epochRawValue: UInt64,
        forceKeyframe: Bool,
        completion: @escaping @Sendable (
            Result<H264CompressionOutcome, TrailError>
        ) -> Void
    )

    func invalidate()
}

package protocol H264CompressionSessionFactory: Sendable {
    func makeSession(
        width: Int,
        height: Int,
        configuration: H264EncoderConfiguration,
        mediaQueue: DispatchQueue,
        metricsRecorder: ScreenStreamProducerMetricsRecorder,
        clock: any RuntimeClock
    ) throws -> any H264CompressionSession
}

package struct VideoToolboxH264CompressionSessionFactory:
    H264CompressionSessionFactory
{
    package init() {}

    package func makeSession(
        width: Int,
        height: Int,
        configuration: H264EncoderConfiguration,
        mediaQueue: DispatchQueue,
        metricsRecorder: ScreenStreamProducerMetricsRecorder,
        clock: any RuntimeClock
    ) throws -> any H264CompressionSession {
        try VideoToolboxH264CompressionSession(
            width: width,
            height: height,
            configuration: configuration,
            mediaQueue: mediaQueue,
            metricsRecorder: metricsRecorder,
            clock: clock
        )
    }
}

package enum H264RateControlMode: Sendable, Equatable {
    case lowLatency
    case compatible

    package var profileLevel: CFString {
        switch self {
        case .lowLatency:
            kVTProfileLevel_H264_High_AutoLevel
        case .compatible:
            kVTProfileLevel_H264_Main_AutoLevel
        }
    }

    package var encoderSpecification: CFDictionary {
        var specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ]
        if self == .lowLatency {
            specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
        }
        return specification as CFDictionary
    }
}

package enum H264SessionSelector {
    package static func make<Session>(
        attempt: (H264RateControlMode) throws -> Session,
        onFallback: (any Error) -> Void
    ) throws -> Session {
        do {
            return try attempt(.lowLatency)
        } catch {
            onFallback(error)
            return try attempt(.compatible)
        }
    }
}

package struct VideoToolboxPendingToken: Sendable, Hashable {
    package let rawValue: UInt

    package init(rawValue: UInt) {
        precondition(rawValue > 0)
        self.rawValue = rawValue
    }

    package init?(sourceFrameRefcon: UnsafeMutableRawPointer?) {
        guard let sourceFrameRefcon else { return nil }
        let rawValue = UInt(bitPattern: sourceFrameRefcon)
        guard rawValue > 0 else { return nil }
        self.rawValue = rawValue
    }

    package var sourceFrameRefcon: UnsafeMutableRawPointer {
        // The pointer is an opaque numeric token. It is never dereferenced or released.
        UnsafeMutableRawPointer(bitPattern: rawValue)!
    }
}

package final class VideoToolboxCallbackContext: Sendable {
    package typealias Completion = @Sendable (
        Result<H264CompressionOutcome, TrailError>
    ) -> Void

    private struct Pending: Sendable {
        let epochRawValue: UInt64
        let encodeStartedAtMonotonicNanoseconds: UInt64
        let completion: Completion
    }

    private struct State: Sendable {
        var nextIdentifier: UInt = 1
        var pending: [VideoToolboxPendingToken: Pending] = [:]
        var closed = false
    }

    private let mediaQueue: DispatchQueue
    package let metricsRecorder: ScreenStreamProducerMetricsRecorder
    private let clock: any RuntimeClock
    private let state = Mutex(State())

    package init(
        mediaQueue: DispatchQueue,
        metricsRecorder: ScreenStreamProducerMetricsRecorder = .init(),
        clock: any RuntimeClock = ContinuousRuntimeClock()
    ) {
        self.mediaQueue = mediaQueue
        self.metricsRecorder = metricsRecorder
        self.clock = clock
    }

    package var pendingCount: Int {
        state.withLock { $0.pending.count }
    }

    package var isClosed: Bool {
        state.withLock { $0.closed }
    }

    package func register(
        epochRawValue: UInt64,
        completion: @escaping Completion
    ) -> Result<VideoToolboxPendingToken, TrailError> {
        state.withLock { state in
            guard !state.closed else {
                return .failure(TrailError(
                    code: .cancelled,
                    message: "The VideoToolbox compression session is closed."
                ))
            }
            guard state.nextIdentifier < UInt.max else {
                return .failure(TrailError(
                    code: .hostTransportUnavailable,
                    message: "The VideoToolbox H.264 pending-frame identifier space was exhausted."
                ))
            }

            let token = VideoToolboxPendingToken(rawValue: state.nextIdentifier)
            state.nextIdentifier += 1
            state.pending[token] = Pending(
                epochRawValue: epochRawValue,
                encodeStartedAtMonotonicNanoseconds: clock.now(),
                completion: completion
            )
            return .success(token)
        }
    }

    @discardableResult
    package func resolve(
        _ token: VideoToolboxPendingToken,
        with result: Result<H264CompressionOutcome, TrailError>
    ) -> Bool {
        resolve(token) { _ in result }
    }

    /// Removes the pending token before materializing the sample, so a late or duplicate
    /// VideoToolbox callback cannot copy the same CMBlockBuffer twice.
    @discardableResult
    package func resolve(
        _ token: VideoToolboxPendingToken,
        makeResult: (UInt64) -> Result<H264CompressionOutcome, TrailError>
    ) -> Bool {
        let pending = state.withLock { state in
            state.pending.removeValue(forKey: token)
        }
        guard let pending else { return false }
        metricsRecorder.recordEncode(
            epochRawValue: pending.epochRawValue,
            durationNanoseconds: ScreenStreamSaturating.elapsed(
                from: pending.encodeStartedAtMonotonicNanoseconds,
                to: clock.now()
            )
        )
        let result = makeResult(pending.epochRawValue)
        mediaQueue.async {
            pending.completion(result)
        }
        return true
    }

    @discardableResult
    package func failAll(with error: TrailError) -> Int {
        let pending = state.withLock { state -> [Pending] in
            state.closed = true
            let pending = Array(state.pending.values)
            state.pending.removeAll(keepingCapacity: false)
            return pending
        }
        for frame in pending {
            mediaQueue.async {
                frame.completion(.failure(error))
            }
        }
        return pending.count
    }
}

private final class VideoToolboxH264CompressionSession:
    H264CompressionSession,
    Sendable
{
    private struct State {
        let session: VTCompressionSession
        var invalidated = false
    }

    private let callbackContext: VideoToolboxCallbackContext
    private let state: Mutex<State>

    package init(
        width: Int,
        height: Int,
        configuration: H264EncoderConfiguration,
        mediaQueue: DispatchQueue,
        metricsRecorder: ScreenStreamProducerMetricsRecorder,
        clock: any RuntimeClock
    ) throws {
        let callbackContext = VideoToolboxCallbackContext(
            mediaQueue: mediaQueue,
            metricsRecorder: metricsRecorder,
            clock: clock
        )
        let session = try H264SessionSelector.make(
            attempt: { mode in
                try Self.makeConfiguredCompressionSession(
                    width: width,
                    height: height,
                    configuration: configuration,
                    mode: mode,
                    callbackContext: callbackContext
                )
            },
            onFallback: { error in
                H264EncodingLog.runtime.debug(
                    "VideoToolbox LLRC H.264 setup failed; falling back to compatible hardware H.264: \(error: error)"
                )
            }
        )
        self.callbackContext = callbackContext
        state = Mutex(State(session: session))
    }

    deinit {
        invalidate()
    }

    package func encode(
        pixelBuffer: CVPixelBuffer,
        presentationTime: CMTime,
        epochRawValue: UInt64,
        forceKeyframe: Bool,
        completion: @escaping @Sendable (
            Result<H264CompressionOutcome, TrailError>
        ) -> Void
    ) {
        let session = state.withLock { state -> VTCompressionSession? in
            state.invalidated ? nil : state.session
        }
        guard let session else {
            completion(.failure(TrailError(
                code: .cancelled,
                message: "The VideoToolbox compression session is closed."
            )))
            return
        }

        let frameProperties: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil
        var infoFlags = VTEncodeInfoFlags()
        let pendingToken: VideoToolboxPendingToken
        switch callbackContext.register(epochRawValue: epochRawValue, completion: completion) {
        case let .success(token):
            pendingToken = token
        case let .failure(error):
            completion(.failure(error))
            return
        }
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTime,
            // Let LLRC derive duration from the regular PTS sequence. Supplying both a fixed
            // duration and ExpectedFrameRate makes current Apple Silicon drop every other native
            // Simulator frame, while the equivalent Node oracle correctly leaves it invalid.
            duration: .invalid,
            frameProperties: frameProperties,
            sourceFrameRefcon: pendingToken.sourceFrameRefcon,
            infoFlagsOut: &infoFlags
        )
        if status != noErr {
            callbackContext.resolve(pendingToken, with: .failure(Self.videoToolboxError(
                "VideoToolbox rejected an H.264 frame.",
                status: status
            )))
        } else if infoFlags.contains(.frameDropped) {
            callbackContext.resolve(pendingToken, with: .success(.dropped))
        }
    }

    package func invalidate() {
        let session = state.withLock { state -> VTCompressionSession? in
            guard !state.invalidated else { return nil }
            state.invalidated = true
            return state.session
        }
        guard let session else { return }
        let flushStatus = VTCompressionSessionCompleteFrames(
            session,
            untilPresentationTimeStamp: .invalid
        )
        if flushStatus != noErr {
            H264EncodingLog.runtime.debug(
                "VideoToolbox could not flush all pending H.264 frames before invalidation; osStatus=\(flushStatus, privacy: .public)"
            )
        }
        VTCompressionSessionInvalidate(session)

        let pendingError: TrailError
        if flushStatus == noErr {
            pendingError = TrailError(
                code: .cancelled,
                message: "The VideoToolbox compression session closed before a frame completed."
            )
        } else {
            pendingError = Self.videoToolboxError(
                "VideoToolbox could not flush a pending H.264 frame before closing.",
                status: flushStatus
            )
        }
        let failedFrameCount = callbackContext.failAll(with: pendingError)
        if failedFrameCount > 0 {
            H264EncodingLog.runtime.debug(
                "Failed unresolved H.264 frames during VideoToolbox invalidation; count=\(failedFrameCount, privacy: .public)"
            )
        }
    }

    private static func makeConfiguredCompressionSession(
        width: Int,
        height: Int,
        configuration: H264EncoderConfiguration,
        mode: H264RateControlMode,
        callbackContext: VideoToolboxCallbackContext
    ) throws -> VTCompressionSession {
        let session = try createCompressionSession(
            width: width,
            height: height,
            encoderSpecification: mode.encoderSpecification,
            callbackContext: callbackContext
        )
        do {
            try configure(session, with: configuration, mode: mode)
            return session
        } catch {
            VTCompressionSessionInvalidate(session)
            throw error
        }
    }

    private static func createCompressionSession(
        width: Int,
        height: Int,
        encoderSpecification: CFDictionary,
        callbackContext: VideoToolboxCallbackContext
    ) throws -> VTCompressionSession {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: encoderSpecification,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: videoToolboxH264OutputCallback,
            refcon: Unmanaged.passUnretained(callbackContext).toOpaque(),
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw videoToolboxError(
                "A VideoToolbox H.264 compression session could not be created.",
                status: status,
                code: .capabilityUnavailable
            )
        }
        return session
    }

    private static func configure(
        _ session: VTCompressionSession,
        with configuration: H264EncoderConfiguration,
        mode: H264RateControlMode
    ) throws {
        try set(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        try set(session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        switch mode {
        case .lowLatency:
            // LLRC itself selects the low-delay DPB. Current Apple Silicon rejects AllowOpenGOP
            // and PrioritizeEncodingSpeedOverQuality here; ReferenceBufferCount also changes the
            // native 60 Hz path into an all-intra/drop-heavy stream, so none is layered on LLRC.
            break
        case .compatible:
            try set(session, kVTCompressionPropertyKey_AllowOpenGOP, kCFBooleanFalse)
            try set(
                session,
                kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                kCFBooleanTrue
            )
        }
        try set(session, kVTCompressionPropertyKey_MaximizePowerEfficiency, kCFBooleanFalse)
        try set(session, kVTCompressionPropertyKey_ProfileLevel, mode.profileLevel)
        try set(
            session,
            kVTCompressionPropertyKey_ExpectedFrameRate,
            NSNumber(value: configuration.targetFrameRate)
        )
        try set(
            session,
            kVTCompressionPropertyKey_AverageBitRate,
            NSNumber(value: configuration.averageBitRate)
        )
        try set(
            session,
            kVTCompressionPropertyKey_MaxKeyFrameInterval,
            NSNumber(value: configuration.maximumKeyFrameInterval)
        )
        let status = VTCompressionSessionPrepareToEncodeFrames(session)
        guard status == noErr else {
            throw videoToolboxError(
                "VideoToolbox could not prepare the H.264 encoder.",
                status: status
            )
        }
    }

    private static func set(
        _ session: VTCompressionSession,
        _ key: CFString,
        _ value: CFTypeRef?
    ) throws {
        let status = VTSessionSetProperty(session, key: key, value: value)
        guard status == noErr else {
            throw videoToolboxError(
                "VideoToolbox rejected an H.264 encoder property.",
                status: status
            )
        }
    }

    fileprivate static func videoToolboxError(
        _ message: String,
        status: OSStatus,
        code: TrailErrorCode = .hostTransportUnavailable
    ) -> TrailError {
        TrailError(
            code: code,
            message: message,
            retryable: code == .hostTransportUnavailable,
            details: [.init(key: "osStatus", value: String(status))]
        )
    }
}

private let videoToolboxH264OutputCallback: VTCompressionOutputCallback = {
    outputCallbackRefCon, sourceFrameRefcon, status, infoFlags, sampleBuffer in
    guard let outputCallbackRefCon else {
        H264EncodingLog.runtime.debug(
            "VideoToolbox invoked the H.264 callback without its session context."
        )
        return
    }
    let callbackContext = Unmanaged<VideoToolboxCallbackContext>
        .fromOpaque(outputCallbackRefCon)
        .takeUnretainedValue()
    guard let pendingToken = VideoToolboxPendingToken(
        sourceFrameRefcon: sourceFrameRefcon
    ) else {
        H264EncodingLog.runtime.debug(
            "VideoToolbox invoked the H.264 callback without a pending-frame token."
        )
        return
    }

    if !callbackContext.resolve(pendingToken, makeResult: { epochRawValue in
        if status != noErr {
            return .failure(VideoToolboxH264CompressionSession.videoToolboxError(
                "VideoToolbox failed while encoding an H.264 frame.",
                status: status
            ))
        }
        if infoFlags.contains(.frameDropped) {
            return .success(.dropped)
        }
        if let sampleBuffer {
            return H264SampleReader.read(
                sampleBuffer,
                epochRawValue: epochRawValue,
                metricsRecorder: callbackContext.metricsRecorder
            ).map(H264CompressionOutcome.encoded)
        }
        return .failure(TrailError(
            code: .hostTransportUnavailable,
            message: "VideoToolbox completed an H.264 frame without a sample buffer.",
            retryable: true
        ))
    }) {
        H264EncodingLog.runtime.debug(
            "Ignored a late or duplicate VideoToolbox H.264 callback; token=\(pendingToken, privacy: .private)"
        )
    }
}

package enum H264SampleReader {
    package static func read(
        _ sampleBuffer: CMSampleBuffer,
        epochRawValue: UInt64,
        metricsRecorder: ScreenStreamProducerMetricsRecorder
    ) -> Result<H264CompressionOutput, TrailError> {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer)
        else {
            return .failure(TrailError(
                code: .hostTransportUnavailable,
                message: "VideoToolbox returned an H.264 sample whose data is not ready.",
                retryable: true
            ))
        }
        let payloadLength = CMBlockBufferGetDataLength(blockBuffer)
        guard payloadLength > 0, payloadLength <= ScreenStreamLimits.maximumPayloadBytes else {
            return .failure(TrailError(
                code: .hostTransportUnavailable,
                message: "VideoToolbox returned an empty or oversized H.264 sample.",
                details: [.init(key: "bytes", value: String(payloadLength))]
            ))
        }
        let payload: Data
        switch materializePayload(
            from: blockBuffer,
            byteCount: payloadLength,
            epochRawValue: epochRawValue,
            metricsRecorder: metricsRecorder
        ) {
        case let .success(data):
            payload = data
        case let .failure(error):
            return .failure(error)
        }

        let isKeyframe = sampleIsKeyframe(sampleBuffer, payload: payload)
        var configuration: Data?
        if isKeyframe {
            guard let description = CMSampleBufferGetFormatDescription(sampleBuffer) else {
                return .failure(TrailError(
                    code: .hostTransportUnavailable,
                    message: "An H.264 IDR did not include a format description."
                ))
            }
            do {
                configuration = try H264AVCCBuilder.decoderConfiguration(from: description)
            } catch let error as TrailError {
                return .failure(error)
            } catch {
                return .failure(TrailError(
                    code: .hostTransportUnavailable,
                    message: "The H.264 avcC decoder configuration could not be built."
                ))
            }
        }
        return .success(H264CompressionOutput(
            isKeyframe: isKeyframe,
            decoderConfiguration: configuration,
            payload: payload
        ))
    }

    package static func materializePayload(
        from blockBuffer: CMBlockBuffer,
        byteCount: Int,
        epochRawValue: UInt64,
        metricsRecorder: ScreenStreamProducerMetricsRecorder
    ) -> Result<Data, TrailError> {
        var payload = Data(count: byteCount)
        let copyStatus = payload.withUnsafeMutableBytes { bytes -> OSStatus in
            guard let baseAddress = bytes.baseAddress else {
                return kCMBlockBufferBadPointerParameterErr
            }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: byteCount,
                destination: baseAddress
            )
        }
        guard copyStatus == noErr else {
            return .failure(VideoToolboxH264CompressionSession.videoToolboxError(
                "The H.264 AVCC access unit could not be copied.",
                status: copyStatus
            ))
        }
        metricsRecorder.recordEncodedPayloadMaterialization(
            epochRawValue: epochRawValue,
            byteCount: byteCount
        )
        return .success(payload)
    }

    private static func sampleIsKeyframe(
        _ sampleBuffer: CMSampleBuffer,
        payload: Data
    ) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[CFString: Any]],
            let first = attachments.first
        else {
            return accessUnitContainsIDR(payload, sampleBuffer: sampleBuffer)
        }
        // CoreMedia defines NotSync by key presence. LLRC can bridge its value as false and can
        // also publish DependsOnOthers=false for a P picture, so neither Boolean value is a valid
        // positive sync signal. The AVCC NAL type is the authoritative positive IDR signal.
        if first[kCMSampleAttachmentKey_NotSync] != nil { return false }
        return accessUnitContainsIDR(payload, sampleBuffer: sampleBuffer)
    }

    private static func accessUnitContainsIDR(
        _ payload: Data,
        sampleBuffer: CMSampleBuffer
    ) -> Bool {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            return false
        }
        var nalUnitHeaderLength: Int32 = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            description,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: nil,
            nalUnitHeaderLengthOut: &nalUnitHeaderLength
        )
        guard status == noErr else { return false }
        return H264AVCCAccessUnit.containsIDR(
            payload,
            nalUnitHeaderLength: Int(nalUnitHeaderLength)
        )
    }
}

package enum H264AVCCAccessUnit {
    package static func containsIDR(_ payload: Data, nalUnitHeaderLength: Int) -> Bool {
        guard !payload.isEmpty,
              (1 ... 4).contains(nalUnitHeaderLength),
              nalUnitHeaderLength != 3
        else { return false }

        return payload.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                return false
            }
            var offset = 0
            while offset <= bytes.count - nalUnitHeaderLength {
                var nalUnitLength = 0
                for index in 0 ..< nalUnitHeaderLength {
                    let (shifted, overflow) = nalUnitLength.multipliedReportingOverflow(by: 256)
                    guard !overflow else { return false }
                    let (nextLength, additionOverflow) = shifted.addingReportingOverflow(
                        Int(baseAddress[offset + index])
                    )
                    guard !additionOverflow else { return false }
                    nalUnitLength = nextLength
                }
                offset += nalUnitHeaderLength
                guard nalUnitLength > 0, nalUnitLength <= bytes.count - offset else {
                    return false
                }
                if baseAddress[offset] & 0x1F == 5 { return true }
                offset += nalUnitLength
            }
            return false
        }
    }
}

package enum H264AVCCBuilder {
    private static let maximumDecoderConfigurationBytes = 1_048_576

    package static func decoderConfiguration(from description: CMFormatDescription) throws -> Data {
        if let atom = try decoderConfigurationAtom(from: description) {
            return atom
        }

        var parameterSetCount = 0
        var nalUnitHeaderLength: Int32 = 0
        var firstPointer: UnsafePointer<UInt8>?
        var firstSize = 0
        let firstStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            description,
            parameterSetIndex: 0,
            parameterSetPointerOut: &firstPointer,
            parameterSetSizeOut: &firstSize,
            parameterSetCountOut: &parameterSetCount,
            nalUnitHeaderLengthOut: &nalUnitHeaderLength
        )
        guard firstStatus == noErr, parameterSetCount >= 2 else {
            throw VideoToolboxH264CompressionSession.videoToolboxError(
                "The H.264 format description does not contain SPS/PPS parameter sets.",
                status: firstStatus
            )
        }
        var parameterSets: [Data] = []
        parameterSets.reserveCapacity(parameterSetCount)
        for index in 0 ..< parameterSetCount {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                description,
                parameterSetIndex: index,
                parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            guard status == noErr, let pointer, size > 0 else {
                throw VideoToolboxH264CompressionSession.videoToolboxError(
                    "An H.264 parameter set could not be read.",
                    status: status
                )
            }
            parameterSets.append(Data(bytes: pointer, count: size))
        }
        return try decoderConfiguration(
            parameterSets: parameterSets,
            nalUnitHeaderLength: Int(nalUnitHeaderLength)
        )
    }

    private static func decoderConfigurationAtom(
        from description: CMFormatDescription
    ) throws -> Data? {
        guard let extensionValue = CMFormatDescriptionGetExtension(
            description,
            extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) else {
            return nil
        }
        guard let atoms = extensionValue as? [String: Any] else {
            throw invalidConfiguration(
                "The H.264 sample-description extension atoms are not a dictionary."
            )
        }
        guard let rawAtom = atoms["avcC"] else {
            return nil
        }

        let atom: Data
        if let data = rawAtom as? Data {
            atom = data
        } else if let values = rawAtom as? [Any],
                  values.count == 1,
                  let data = values.first as? Data
        {
            atom = data
        } else {
            throw invalidConfiguration(
                "The H.264 sample description must contain exactly one avcC atom payload."
            )
        }

        try validateDecoderConfiguration(atom)
        return atom
    }

    package static func decoderConfiguration(
        parameterSets: [Data],
        nalUnitHeaderLength: Int
    ) throws -> Data {
        let sequenceParameterSets = parameterSets.filter { ($0.first.map { $0 & 0x1F }) == 7 }
        let pictureParameterSets = parameterSets.filter { ($0.first.map { $0 & 0x1F }) == 8 }
        guard let firstSPS = sequenceParameterSets.first,
              firstSPS.count >= 4,
              !pictureParameterSets.isEmpty,
              sequenceParameterSets.count <= 31,
              pictureParameterSets.count <= 255,
              (1 ... 4).contains(nalUnitHeaderLength),
              nalUnitHeaderLength != 3,
              parameterSets.allSatisfy({ $0.count <= Int(UInt16.max) })
        else {
            throw invalidConfiguration(
                "The H.264 parameter sets cannot form a bounded avcC record."
            )
        }
        guard !profileUsesExtendedSyntax(firstSPS[1]) else {
            throw invalidConfiguration(
                "A High-profile H.264 stream requires the complete avcC atom from its format description."
            )
        }

        let resultSize = sequenceParameterSets.reduce(7) { $0 + 2 + $1.count }
            + pictureParameterSets.reduce(1) { $0 + 2 + $1.count }
        guard resultSize <= maximumDecoderConfigurationBytes else {
            throw invalidConfiguration(
                "The H.264 parameter sets exceed the bounded avcC configuration size."
            )
        }

        var result = Data()
        result.reserveCapacity(resultSize)
        result.append(1)
        result.append(firstSPS[1])
        result.append(firstSPS[2])
        result.append(firstSPS[3])
        result.append(0xFC | UInt8(nalUnitHeaderLength - 1))
        result.append(0xE0 | UInt8(sequenceParameterSets.count))
        for parameterSet in sequenceParameterSets {
            appendLengthAndBytes(parameterSet, to: &result)
        }
        result.append(UInt8(pictureParameterSets.count))
        for parameterSet in pictureParameterSets {
            appendLengthAndBytes(parameterSet, to: &result)
        }
        try validateDecoderConfiguration(result)
        return result
    }

    private static func validateDecoderConfiguration(_ data: Data) throws {
        guard data.count >= 7, data.count <= maximumDecoderConfigurationBytes else {
            throw invalidConfiguration(
                "The H.264 avcC atom is empty, truncated, or oversized.",
                byteCount: data.count
            )
        }

        var cursor = DecoderConfigurationCursor(bytes: Array(data))
        guard try cursor.readByte() == 1 else {
            throw invalidConfiguration("The H.264 avcC atom has an unsupported version.")
        }
        let profile = try cursor.readByte()
        let profileCompatibility = try cursor.readByte()
        let level = try cursor.readByte()

        let lengthSizeField = try cursor.readByte()
        guard lengthSizeField & 0xFC == 0xFC else {
            throw invalidConfiguration("The H.264 avcC NAL-length field has invalid reserved bits.")
        }
        let nalUnitHeaderLength = Int(lengthSizeField & 0x03) + 1
        guard nalUnitHeaderLength != 3 else {
            throw invalidConfiguration("The H.264 avcC atom declares a three-byte NAL length.")
        }

        let sequenceParameterSetCountField = try cursor.readByte()
        guard sequenceParameterSetCountField & 0xE0 == 0xE0 else {
            throw invalidConfiguration("The H.264 avcC SPS-count field has invalid reserved bits.")
        }
        let sequenceParameterSetCount = Int(sequenceParameterSetCountField & 0x1F)
        guard sequenceParameterSetCount > 0 else {
            throw invalidConfiguration("The H.264 avcC atom does not contain an SPS.")
        }

        var firstSequenceParameterSet: [UInt8]?
        for index in 0 ..< sequenceParameterSetCount {
            let parameterSet = try cursor.readNALUnit(expectedType: 7)
            if index == 0 {
                firstSequenceParameterSet = Array(parameterSet)
            }
        }

        let pictureParameterSetCount = Int(try cursor.readByte())
        guard pictureParameterSetCount > 0 else {
            throw invalidConfiguration("The H.264 avcC atom does not contain a PPS.")
        }
        for _ in 0 ..< pictureParameterSetCount {
            _ = try cursor.readNALUnit(expectedType: 8)
        }

        guard let firstSequenceParameterSet,
              firstSequenceParameterSet.count >= 4,
              firstSequenceParameterSet[1] == profile,
              firstSequenceParameterSet[2] == profileCompatibility,
              firstSequenceParameterSet[3] == level
        else {
            throw invalidConfiguration(
                "The H.264 avcC profile fields do not match its first SPS."
            )
        }

        if profileUsesExtendedSyntax(profile) {
            let chromaFormatField = try cursor.readByte()
            let bitDepthLumaField = try cursor.readByte()
            let bitDepthChromaField = try cursor.readByte()
            guard chromaFormatField & 0xFC == 0xFC,
                  bitDepthLumaField & 0xF8 == 0xF8,
                  bitDepthChromaField & 0xF8 == 0xF8
            else {
                throw invalidConfiguration(
                    "The High-profile H.264 avcC extension has invalid reserved bits."
                )
            }

            let sequenceParameterSetExtensionCount = Int(try cursor.readByte())
            for _ in 0 ..< sequenceParameterSetExtensionCount {
                _ = try cursor.readNALUnit(expectedType: 13)
            }
        }

        guard cursor.isAtEnd else {
            throw invalidConfiguration("The H.264 avcC atom contains unparsed trailing bytes.")
        }
    }

    private static func profileUsesExtendedSyntax(_ profile: UInt8) -> Bool {
        switch profile {
        case 44, 83, 86, 100, 110, 118, 122, 128, 134, 135, 138, 139, 144, 244:
            true
        default:
            false
        }
    }

    private static func invalidConfiguration(
        _ message: String,
        byteCount: Int? = nil
    ) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: message,
            details: byteCount.map { [.init(key: "bytes", value: String($0))] } ?? []
        )
    }

    private static func appendLengthAndBytes(_ data: Data, to destination: inout Data) {
        let length = UInt16(data.count)
        destination.append(UInt8(length >> 8))
        destination.append(UInt8(length & 0xFF))
        destination.append(data)
    }

    private struct DecoderConfigurationCursor {
        let bytes: [UInt8]
        var offset = 0

        var isAtEnd: Bool {
            offset == bytes.count
        }

        mutating func readByte() throws -> UInt8 {
            guard offset < bytes.count else {
                throw H264AVCCBuilder.invalidConfiguration(
                    "The H.264 avcC atom ended before all fields were present."
                )
            }
            defer { offset += 1 }
            return bytes[offset]
        }

        mutating func readNALUnit(expectedType: UInt8) throws -> ArraySlice<UInt8> {
            let highByte = UInt16(try readByte())
            let lowByte = UInt16(try readByte())
            let length = Int((highByte << 8) | lowByte)
            guard length > 0,
                  length <= bytes.count - offset
            else {
                throw H264AVCCBuilder.invalidConfiguration(
                    "The H.264 avcC atom contains a truncated parameter set."
                )
            }

            let end = offset + length
            let parameterSet = bytes[offset ..< end]
            offset = end
            guard let header = parameterSet.first,
                  header & 0x1F == expectedType
            else {
                throw H264AVCCBuilder.invalidConfiguration(
                    "The H.264 avcC atom contains an unexpected parameter-set NAL type."
                )
            }
            return parameterSet
        }
    }
}
