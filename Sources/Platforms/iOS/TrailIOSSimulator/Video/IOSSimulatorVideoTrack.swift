import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import Synchronization
import TrailRuntime
import VideoToolbox

/// One panel of a video: the panel's frames as its native buffer lies (no turn, a size that never
/// changes), HEVC on the hardware encoder, written as a fragmented MP4 so nothing piles up in
/// memory and a crash leaves the file readable up to its last fragment. The simulator only draws
/// on damage, so the track is variable frame rate: a still screen costs nothing.
///
/// Memory stays flat: a small pool of 4:2:0 buffers, at most `maximumInFlight` frames inside the
/// encoder, and a frame that arrives while the encoder is full replaces the one waiting (the
/// skipped ones are counted, never queued).
///
/// Media-queue confined: `append` and `finish` run on the queue given at init.
final class IOSSimulatorVideoTrack: Sendable {
    struct Statistics: Sendable, Hashable {
        var receivedFrames: UInt64 = 0
        var encodedFrames: UInt64 = 0
        var writtenFrames: UInt64 = 0
        /// Frames replaced while the encoder was busy, or refused by a writer that was not ready.
        var skippedFrames: UInt64 = 0
        var writtenBytes: UInt64 = 0
        var identicalFrames = ScreenVideoFrameRuns()
    }

    static let maximumInFlight = 2
    static let keyframeIntervalSeconds = 2.0
    static let fragmentIntervalSeconds = 1.0

    private struct State {
        var inFlight = 0
        var pending: IOSSimulatorFramebuffer?
        /// The last picture handed to the encoder: drawn again just before the end, because a
        /// fragmented movie gives its last sample no duration of its own.
        var last: StablePixelBuffer?
        var lastPresentation: CMTime = .invalid
        var file: File?
        var failed = false
        var finished = false
        var statistics = Statistics()
        var generation: UInt64 = 0
        var lastConfirmed: UInt64?

        /// In-flight callbacks from before a loss cannot restart a run across it.
        mutating func interrupt() {
            generation &+= 1
            lastConfirmed = nil
            statistics.identicalFrames.interrupt()
        }

        mutating func confirm(_ observation: Observation, sample: CMSampleBuffer) {
            guard observation.generation == generation else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let time = observation.nanoseconds
            guard pts == CMTime(value: Int64(time), timescale: 1_000_000_000),
                  lastConfirmed.map({ time > $0 }) ?? true else {
                interrupt()
                return
            }
            statistics.identicalFrames.observe(
                at: time, matchingPrevious: observation.matches && lastConfirmed == observation.previous
            )
            lastConfirmed = time
        }
    }

    /// Only timing and the result of the comparison cross the encoder callback.
    private struct Observation: Sendable {
        let generation: UInt64
        let nanoseconds: UInt64
        let previous: UInt64?
        let matches: Bool
    }

    /// Safety invariant: the pool buffer is never written again after the transfer that fills it.
    /// TODO(R5-CoreVideo-Sendable): remove when CoreVideo annotates CVPixelBuffer.
    private struct StablePixelBuffer: @unchecked Sendable {
        let value: CVPixelBuffer
    }

    /// Safety invariant: the writer and its input are only touched under the state mutex, from
    /// the encoder's serial output callback and from `finish` after the encoder drained.
    private struct File: @unchecked Sendable {
        let writer: AVAssetWriter
        let input: AVAssetWriterInput
    }

    /// Safety invariant: both sessions are only used on `mediaQueue` (the encoder's output
    /// callback only touches `state` and the writer, under the mutex).
    private struct Sessions: @unchecked Sendable {
        let compression: VTCompressionSession
        let transfer: VTPixelTransferSession
        let pool: CVPixelBufferPool
    }

    let url: URL
    let width: Int
    let height: Int
    private let startNanoseconds: UInt64
    private let mediaQueue: DispatchQueue
    private let sessions: Sessions
    private let state = Mutex(State())

    init(
        url: URL,
        width: Int,
        height: Int,
        startNanoseconds: UInt64,
        mediaQueue: DispatchQueue
    ) throws {
        self.url = url
        self.width = width
        self.height = height
        self.startNanoseconds = startNanoseconds
        self.mediaQueue = mediaQueue
        sessions = try Self.makeSessions(width: width, height: height)
    }

    func statistics() -> Statistics {
        state.withLock { $0.statistics }
    }

    /// Hands the frame to the encoder, or keeps it as the next one while the encoder is full.
    func append(_ frame: IOSSimulatorFramebuffer) {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let admitted = state.withLock { state -> Bool in
            guard !state.failed, !state.finished else { return false }
            state.statistics.receivedFrames &+= 1
            guard state.inFlight < Self.maximumInFlight else {
                if state.pending != nil { state.statistics.skippedFrames &+= 1 }
                // SimulatorKit may redraw the pending surface before it gets copied.
                state.interrupt()
                state.pending = frame
                return false
            }
            state.inFlight += 1
            return true
        }
        if admitted { encode(frame) }
    }

    /// Drains the encoder and closes the file at `stopNanoseconds`: the last picture lasts until
    /// then, however long the screen stayed still.
    func finish(stopNanoseconds: UInt64) async -> Statistics {
        let (last, lastPresentation) = mediaQueue.sync {
            state.withLock { state in
                state.finished = true
                state.pending = nil
                return (state.last, state.lastPresentation)
            }
        }
        let stop = presentationTime(stopNanoseconds)
        // A sample at the end itself would be cut by `endSession`; one millisecond before it
        // lasts until the end.
        let closing = CMTimeSubtract(stop, CMTime(value: 1, timescale: 1_000))
        if let last, lastPresentation.isValid, closing > lastPresentation {
            submit(last.value, at: closing, observation: nil)
        }
        let drainStatus = VTCompressionSessionCompleteFrames(sessions.compression, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(sessions.compression)
        VTPixelTransferSessionInvalidate(sessions.transfer)
        if let file = state.withLock({ $0.file }), file.writer.status == .writing {
            let (writer, input) = (file.writer, file.input)
            input.markAsFinished()
            // The end gives the last sample its duration; without it the duration is guessed
            // and the video runs long.
            writer.endSession(atSourceTime: max(stop, lastPresentation))
            await writer.finishWriting()
            if writer.status != .completed {
                IOSSimulatorLog.runtime.debug(
                    "Video track did not close cleanly; url=\(self.url.lastPathComponent, privacy: .private) cause=\(writer.error, privacy: .private)"
                )
            }
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?
            .uint64Value ?? 0
        return state.withLock { state in
            state.statistics.writtenBytes = size
            if drainStatus != noErr || state.failed || state.file?.writer.status != .completed || size == 0 {
                state.statistics.identicalFrames = ScreenVideoFrameRuns()
            }
            return state.statistics
        }
    }

    private func presentationTime(_ nanoseconds: UInt64) -> CMTime {
        CMTime(
            value: CMTimeValue(nanoseconds &- min(nanoseconds, startNanoseconds)),
            timescale: 1_000_000_000
        )
    }

    private func encode(_ frame: IOSSimulatorFramebuffer, delayed: Bool = false) {
        let buffer: CVPixelBuffer
        do {
            buffer = try copy(frame)
        } catch {
            state.withLock { $0.interrupt() }
            IOSSimulatorLog.runtime.debug(
                "Video frame could not be copied; cause=\(error: error)"
            )
            completeOne()
            return
        }
        let time = presentationTime(frame.capturedAtMonotonicNanoseconds)
        let accepted = state.withLock { state -> (StablePixelBuffer?, CMTime, UInt64)? in
            guard !state.lastPresentation.isValid || time > state.lastPresentation else {
                state.interrupt()
                return nil
            }
            let prior = (state.last, state.lastPresentation, state.generation)
            state.last = StablePixelBuffer(value: buffer)
            state.lastPresentation = time
            return prior
        }
        guard let (prior, previousTime, generation) = accepted else {
            completeOne()
            return
        }
        let observation: Observation?
        if delayed {
            observation = nil
        } else {
            // These two pool buffers are immutable. Comparing outside the lock lets
            // the output callback keep writing while this queue reads the planes.
            let previous = previousTime.isValid ? UInt64(previousTime.value) : nil
            let current = UInt64(time.value)
            let matches = if let prior, let previous, current - previous <= VideoEditPlan.maximumSampleGap {
                Self.identicalPixels(prior.value, buffer)
            } else {
                false
            }
            observation = Observation(generation: generation, nanoseconds: current, previous: previous, matches: matches)
        }
        submit(buffer, at: time, observation: observation)
    }

    private func submit(_ buffer: CVPixelBuffer, at time: CMTime, observation: Observation?) {
        var flags = VTEncodeInfoFlags()
        let status = VTCompressionSessionEncodeFrame(
            sessions.compression,
            imageBuffer: buffer,
            presentationTimeStamp: time,
            duration: .invalid,
            frameProperties: nil,
            infoFlagsOut: &flags
        ) { [weak self] status, flags, sample in
            self?.encoded(status: status, flags: flags, sample: sample, observation: observation)
        }
        if status != noErr || flags.contains(.frameDropped) { state.withLock { $0.interrupt() } }
        if status != noErr {
            IOSSimulatorLog.runtime.debug("Video frame was refused by the encoder; osStatus=\(status, privacy: .public)")
            completeOne()
        }
    }

    /// Runs on VideoToolbox's output thread.
    private func encoded(status: OSStatus, flags: VTEncodeInfoFlags, sample: CMSampleBuffer?, observation: Observation?) {
        defer { mediaQueue.async { [weak self] in self?.completeOne() } }
        guard status == noErr, let sample else {
            state.withLock { $0.interrupt() }
            IOSSimulatorLog.runtime.debug("Video frame failed to encode; osStatus=\(status, privacy: .public)")
            return
        }
        state.withLock { state in
            state.statistics.encodedFrames &+= 1
            guard !state.failed else { return }
            do {
                let input = try Self.input(for: sample, url: url, state: &state)
                guard input.isReadyForMoreMediaData, input.append(sample) else {
                    state.interrupt()
                    state.statistics.skippedFrames &+= 1
                    if let error = state.file?.writer.error {
                        state.failed = true
                        IOSSimulatorLog.runtime.debug(
                            "Video writer failed; cause=\(error: error)"
                        )
                    }
                    return
                }
                state.statistics.writtenFrames &+= 1
                if flags.contains(.frameDropped) {
                    state.interrupt()
                } else if let observation {
                    state.confirm(observation, sample: sample)
                }
            } catch {
                state.interrupt()
                state.failed = true
                IOSSimulatorLog.runtime.debug(
                    "Video writer could not start; cause=\(error: error)"
                )
            }
        }
    }

    /// The writer starts on the first encoded sample: the passthrough input needs its format.
    private static func input(
        for sample: CMSampleBuffer,
        url: URL,
        state: inout State
    ) throws -> AVAssetWriterInput {
        if let file = state.file { return file.input }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.movieFragmentInterval = CMTime(seconds: fragmentIntervalSeconds, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = false
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: CMSampleBufferGetFormatDescription(sample)
        )
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            throw TrailError(code: .hostTransportUnavailable, message: "The video track could not take its video input.")
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? TrailError(code: .hostTransportUnavailable, message: "The video file could not be opened.")
        }
        // The video's zero is the recording's start, not the first drawing.
        writer.startSession(atSourceTime: .zero)
        state.file = File(writer: writer, input: input)
        return input
    }

    private func completeOne() {
        dispatchPrecondition(condition: .onQueue(mediaQueue))
        let next = state.withLock { state -> IOSSimulatorFramebuffer? in
            state.inFlight -= 1
            guard !state.finished, let pending = state.pending else { return nil }
            state.pending = nil
            state.inFlight += 1
            return pending
        }
        if let next { encode(next, delayed: true) }
    }

    /// The pool holds NV12 video-range images. Compare all visible Y and interleaved
    /// CbCr samples, ignoring row padding that the pixel transfer need not initialize.
    static func identicalPixels(_ lhs: CVPixelBuffer, _ rhs: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPixelFormatType(lhs) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPixelFormatType(rhs) == CVPixelBufferGetPixelFormatType(lhs),
              CVPixelBufferGetPlaneCount(lhs) == 2, CVPixelBufferGetPlaneCount(rhs) == 2,
              CVPixelBufferLockBaseAddress(lhs, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(lhs, .readOnly) }
        guard CVPixelBufferLockBaseAddress(rhs, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(rhs, .readOnly) }
        for plane in 0..<2 {
            let width = CVPixelBufferGetWidthOfPlane(lhs, plane)
            let height = CVPixelBufferGetHeightOfPlane(lhs, plane)
            let bytes = width * (plane == 0 ? 1 : 2)
            let leftStride = CVPixelBufferGetBytesPerRowOfPlane(lhs, plane)
            let rightStride = CVPixelBufferGetBytesPerRowOfPlane(rhs, plane)
            guard width > 0, height > 0,
                  CVPixelBufferGetWidthOfPlane(rhs, plane) == width,
                  CVPixelBufferGetHeightOfPlane(rhs, plane) == height,
                  leftStride >= bytes, rightStride >= bytes,
                  let left = CVPixelBufferGetBaseAddressOfPlane(lhs, plane),
                  let right = CVPixelBufferGetBaseAddressOfPlane(rhs, plane)
            else { return false }
            if leftStride == bytes, rightStride == bytes {
                if memcmp(left, right, bytes * height) != 0 { return false }
            } else {
                for row in 0..<height {
                    if memcmp(left.advanced(by: row * leftStride), right.advanced(by: row * rightStride), bytes) != 0 {
                        return false
                    }
                }
            }
        }
        return true
    }

    /// SimulatorKit keeps drawing into the surface: the frame is converted into a pool buffer
    /// before it goes to the encoder (BGRA → 4:2:0 halves what the pool holds).
    private func copy(_ frame: IOSSimulatorFramebuffer) throws -> CVPixelBuffer {
        guard frame.width == width, frame.height == height else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The panel's framebuffer changed size during the video.",
                details: [.init(key: "size", value: "\(frame.width)x\(frame.height)")]
            )
        }
        var unmanagedSource: Unmanaged<CVPixelBuffer>?
        let wrapStatus = CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, frame.surface, nil, &unmanagedSource)
        guard wrapStatus == kCVReturnSuccess, let source = unmanagedSource?.takeRetainedValue() else {
            throw TrailError(code: .hostTransportUnavailable, message: "The framebuffer could not be wrapped for the video.")
        }
        var destination: CVPixelBuffer?
        let allocation = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, sessions.pool, &destination)
        guard allocation == kCVReturnSuccess, let destination else {
            throw TrailError(code: .hostTransportUnavailable, message: "The video pixel pool is exhausted.", retryable: true)
        }
        let status = VTPixelTransferSessionTransferImage(sessions.transfer, from: source, to: destination)
        guard status == noErr else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The framebuffer could not be converted for the video.",
                details: [.init(key: "osStatus", value: String(status))]
            )
        }
        return destination
    }

    private static func makeSessions(width: Int, height: Int) throws -> Sessions {
        var compression: VTCompressionSession?
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let created = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &compression
        )
        guard created == noErr, let compression else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The hardware HEVC encoder is unavailable for the video.",
                details: [.init(key: "osStatus", value: String(created))]
            )
        }
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main_AutoLevel,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: keyframeIntervalSeconds,
            kVTCompressionPropertyKey_Quality: 0.75,
        ]
        for (key, value) in properties {
            let status = VTSessionSetProperty(compression, key: key, value: value as CFTypeRef)
            if status != noErr {
                IOSSimulatorLog.runtime.debug(
                    "Video encoder property refused; key=\(key as String, privacy: .private) osStatus=\(status, privacy: .public)"
                )
            }
        }
        VTCompressionSessionPrepareToEncodeFrames(compression)

        var transfer: VTPixelTransferSession?
        let transferStatus = VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transfer)
        guard transferStatus == noErr, let transfer else {
            VTCompressionSessionInvalidate(compression)
            throw TrailError(code: .hostTransportUnavailable, message: "The video pixel transfer could not be created.")
        }

        var pool: CVPixelBufferPool?
        let poolStatus = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            [kCVPixelBufferPoolMinimumBufferCountKey: maximumInFlight + 1] as CFDictionary,
            [
                kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ] as CFDictionary,
            &pool
        )
        guard poolStatus == kCVReturnSuccess, let pool else {
            VTCompressionSessionInvalidate(compression)
            VTPixelTransferSessionInvalidate(transfer)
            throw TrailError(code: .hostTransportUnavailable, message: "The video pixel pool could not be created.")
        }
        return Sessions(compression: compression, transfer: transfer, pool: pool)
    }
}
