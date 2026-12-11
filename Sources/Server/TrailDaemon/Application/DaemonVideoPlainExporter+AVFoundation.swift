#if canImport(AVFoundation)
import AVFoundation
import Foundation
import TrailRuntime
import CoreMedia
import CoreVideo
import TrailMedia
import VideoToolbox

/// Exports a single-display video without frame: the screen upright as the interface draws it.
/// The canvas takes the orientation the video spent most time in; a stretch in the other one is
/// fitted inside it (letterboxed) and a turn cuts straight. One frame at a time from reader to
/// writer, so memory does not grow with the video's length. A foldable exports only in 3D.
enum DaemonVideoPlainExporter {
    private static let logger = TrailLogger(.daemon, "captures")

    static func export(
        captureID: String,
        video: DaemonCaptureManifest.Video,
        directory: URL,
        codec requested: DaemonVideoCodec?,
        rotateByHeldOrientation: Bool = false,
        to file: URL
    ) async throws -> DaemonVideoExport {
        let plan = try DaemonVideoExportPlan(
            captureID: captureID,
            video: video,
            directory: directory,
            rotateByHeldOrientation: rotateByHeldOrientation
        )
        let timeline = plan.timeline
        let segments = plan.segments
        let duration = plan.durationNanoseconds
        // Re-encoding: HEVC unless asked otherwise.
        let codec = requested ?? .hevc
        let canvas = canvasSize(segments: segments, timeline: timeline, duration: duration)

        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: canvas.width,
            AVVideoHeightKey: canvas.height,
            AVVideoCompressionPropertiesKey: [
                // ~8 Mbps for a phone screen; the screen's flat areas need far less.
                AVVideoAverageBitRateKey: max(2_000_000, canvas.width * canvas.height * 3),
                AVVideoAllowFrameReorderingKey: false,
            ],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: canvas.width,
                kCVPixelBufferHeightKey as String: canvas.height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
        )
        guard writer.canAdd(input) else {
            throw TrailError(code: .internal, message: "The export writer refused its video input.")
        }
        writer.add(input)
        // The device's sound, if the video has it; one that cannot be used is left out.
        let audio: VideoAudioTrackWriter?
        if case let .recorded(track) = video.sound {
            audio = await VideoAudioTrackWriter.attach(
                file: directory.appendingPathComponent(track.file),
                startNanoseconds: track.startNanoseconds,
                endNanoseconds: duration,
                to: writer
            )
        } else {
            audio = nil
        }
        guard writer.startWriting() else {
            audio?.cancel()
            throw writer.error ?? TrailError(code: .internal, message: "The export file could not be opened.")
        }
        writer.startSession(atSourceTime: .zero)

        var transform = try Transform(canvas: canvas)
        defer { transform.invalidate() }
        var frames: UInt64 = 0
        var lastTime = CMTime.invalid
        var lastPicture: CVPixelBuffer?
        let end = CMTime(value: CMTimeValue(duration), timescale: 1_000_000_000)
        do {
            for segment in segments {
                let reader = try AVAssetReader(asset: AVURLAsset(url: directory.appendingPathComponent(segment.file)))
                guard let track = try await reader.asset.loadTracks(withMediaType: .video).first else { continue }
                let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                ])
                output.alwaysCopiesSampleData = false
                reader.add(output)
                guard reader.startReading() else {
                    throw reader.error ?? TrailError(code: .internal, message: "A video segment could not be read.")
                }
                while let sample = output.copyNextSampleBuffer() {
                    guard let source = CMSampleBufferGetImageBuffer(sample) else { continue }
                    let time = CMSampleBufferGetPresentationTimeStamp(sample)
                    guard !lastTime.isValid || time > lastTime else { continue }
                    let at = UInt64(max(0, CMTimeGetSeconds(time)) * 1_000_000_000)
                    guard let pool = adaptor.pixelBufferPool else {
                        throw writer.error ?? TrailError(code: .internal, message: "The export writer has no pixel pool.")
                    }
                    let picture = try transform.upright(
                        source,
                        visibleSize: segment.pixelSize,
                        quarterTurns: timeline.quarterTurns(at: at),
                        pool: pool
                    )
                    while !input.isReadyForMoreMediaData {
                        audio?.pump(upTo: time + CMTime(seconds: 1, preferredTimescale: 600))
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    guard adaptor.append(picture, withPresentationTime: time) else {
                        throw writer.error ?? TrailError(code: .internal, message: "The export writer refused a frame.")
                    }
                    audio?.pump(upTo: time + CMTime(seconds: 1, preferredTimescale: 600))
                    lastTime = time
                    lastPicture = picture
                    frames += 1
                }
                if reader.status == .failed {
                    throw reader.error ?? TrailError(code: .internal, message: "A video segment stopped reading.")
                }
            }
            // The writer gives the last sample no duration up to the end: the last picture is
            // drawn again just before it, so the export lasts as long as the video.
            let closing = CMTimeSubtract(end, CMTime(value: 1, timescale: 1_000))
            if let lastPicture, lastTime.isValid, closing > lastTime {
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(5))
                }
                if adaptor.append(lastPicture, withPresentationTime: closing) { lastTime = closing }
            }
            input.markAsFinished()
            try await audio?.drain()
        } catch {
            audio?.cancel()
            writer.cancelWriting()
            do {
                try FileManager.default.removeItem(at: file)
            } catch {
                logger.debug("Failed export file could not be removed", ["file": .private(file.lastPathComponent)])
            }
            throw error
        }
        writer.endSession(atSourceTime: lastTime.isValid ? max(end, lastTime) : end)
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? TrailError(code: .internal, message: "The export did not complete.")
        }
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
        logger.debug(
            "Video exported unframed",
            ["capture": .id(captureID), "frames": .public(frames), "file": .private(file.lastPathComponent)]
        )
        return DaemonVideoExport(
            captureID: captureID,
            file: file,
            width: canvas.width,
            height: canvas.height,
            codec: codec,
            durationNanoseconds: duration,
            frames: frames,
            byteCount: size?.uint64Value ?? 0
        )
    }

    /// The upright size the video spent most time in.
    private static func canvasSize(
        segments: [ScreenVideoSegment],
        timeline: DaemonVideoTimelineReading,
        duration: UInt64
    ) -> (width: Int, height: Int) {
        var time: [String: (width: Int, height: Int, nanoseconds: UInt64)] = [:]
        for (index, segment) in segments.enumerated() {
            let end = index + 1 < segments.count ? segments[index + 1].startNanoseconds : duration
            var cuts = [segment.startNanoseconds]
            cuts += timeline.turns.map(\.t).filter { $0 > segment.startNanoseconds && $0 < end }
            cuts.append(end)
            for (start, stop) in zip(cuts, cuts.dropFirst()) where stop > start {
                let odd = timeline.quarterTurns(at: start) % 2 == 1
                let size = odd
                    ? (width: segment.pixelSize.height, height: segment.pixelSize.width)
                    : (width: segment.pixelSize.width, height: segment.pixelSize.height)
                let key = "\(size.width)x\(size.height)"
                time[key] = (size.width, size.height, (time[key]?.nanoseconds ?? 0) + stop - start)
            }
        }
        let best = time.values.max { $0.nanoseconds < $1.nanoseconds }
        let size = best.map { (width: $0.width, height: $0.height) }
            ?? (width: segments[0].pixelSize.width, height: segments[0].pixelSize.height)
        // Encoders want even sides.
        return (width: size.width & ~1, height: size.height & ~1)
    }

    /// Turns a decoded frame upright and fits it into the canvas.
    private struct Transform {
        let canvas: (width: Int, height: Int)
        private let transfer: VTPixelTransferSession
        private var rotations: [Int: VTPixelRotationSession] = [:]
        private var rotatedPools: [String: CVPixelBufferPool] = [:]
        private var croppedPools: [String: CVPixelBufferPool] = [:]

        init(canvas: (width: Int, height: Int)) throws {
            self.canvas = canvas
            var transfer: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr,
                  let transfer
            else {
                throw TrailError(code: .internal, message: "The export pixel transfer could not be created.")
            }
            VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
            self.transfer = transfer
        }

        mutating func upright(
            _ source: CVPixelBuffer,
            visibleSize: ScreenPixelSize,
            quarterTurns: Int,
            pool: CVPixelBufferPool
        ) throws -> CVPixelBuffer {
            let cropped = try cropToVisible(source, visibleSize: visibleSize)
            let turned = quarterTurns == 0 ? cropped : try rotate(cropped, quarterTurns: quarterTurns)
            var destination: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destination) == kCVReturnSuccess,
                  let destination
            else {
                throw TrailError(code: .internal, message: "The export pixel pool is exhausted.", retryable: true)
            }
            let status = VTPixelTransferSessionTransferImage(transfer, from: turned, to: destination)
            guard status == noErr else {
                throw TrailError(
                    code: .internal,
                    message: "A video frame could not be fitted into the export.",
                    details: [.init(key: "osStatus", value: String(status))]
                )
            }
            return destination
        }

        /// Removes encoder block padding (e.g., physical iPhone HEVC 1216×2656 padded at right and
        /// bottom for a 1206×2622 screen) before rotation and letterboxing.
        private mutating func cropToVisible(
            _ source: CVPixelBuffer,
            visibleSize: ScreenPixelSize
        ) throws -> CVPixelBuffer {
            let sourceWidth = CVPixelBufferGetWidth(source)
            let sourceHeight = CVPixelBufferGetHeight(source)
            let clean = CVImageBufferGetCleanRect(source)
            let originX: Int
            let originY: Int
            let targetWidth: Int
            let targetHeight: Int
            if clean.width > 0, clean.height > 0,
               Int(clean.width.rounded()) < sourceWidth || Int(clean.height.rounded()) < sourceHeight
            {
                originX = max(0, Int(clean.minX.rounded()))
                originY = max(0, Int(clean.minY.rounded()))
                targetWidth = min(sourceWidth - originX, Int(clean.width.rounded()))
                targetHeight = min(sourceHeight - originY, Int(clean.height.rounded()))
            } else if visibleSize.width > 0, visibleSize.height > 0,
                      visibleSize.width <= sourceWidth, visibleSize.height <= sourceHeight,
                      visibleSize.width < sourceWidth || visibleSize.height < sourceHeight
            {
                originX = 0
                originY = 0
                targetWidth = visibleSize.width
                targetHeight = visibleSize.height
            } else {
                return source
            }
            guard targetWidth > 0, targetHeight > 0 else { return source }
            let key = "\(targetWidth)x\(targetHeight)"
            if croppedPools[key] == nil {
                var pool: CVPixelBufferPool?
                CVPixelBufferPoolCreate(nil, nil, [
                    kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
                    kCVPixelBufferWidthKey: targetWidth,
                    kCVPixelBufferHeightKey: targetHeight,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                ] as CFDictionary, &pool)
                croppedPools[key] = pool
            }
            var destination: CVPixelBuffer?
            guard let pool = croppedPools[key],
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destination) == kCVReturnSuccess,
                  let destination
            else {
                throw TrailError(code: .internal, message: "The export crop pixel pool is exhausted.", retryable: true)
            }
            CVPixelBufferLockBaseAddress(source, .readOnly)
            CVPixelBufferLockBaseAddress(destination, [])
            defer {
                CVPixelBufferUnlockBaseAddress(destination, [])
                CVPixelBufferUnlockBaseAddress(source, .readOnly)
            }
            guard let srcBase = CVPixelBufferGetBaseAddress(source),
                  let dstBase = CVPixelBufferGetBaseAddress(destination)
            else {
                throw TrailError(code: .internal, message: "A video frame could not be cropped to its visible screen.")
            }
            let srcStride = CVPixelBufferGetBytesPerRow(source)
            let dstStride = CVPixelBufferGetBytesPerRow(destination)
            let rowBytes = targetWidth * 4
            for row in 0 ..< targetHeight {
                let srcRow = srcBase.advanced(by: (originY + row) * srcStride + originX * 4)
                let dstRow = dstBase.advanced(by: row * dstStride)
                memcpy(dstRow, srcRow, rowBytes)
            }
            return destination
        }

        private mutating func rotate(_ source: CVPixelBuffer, quarterTurns: Int) throws -> CVPixelBuffer {
            let width = CVPixelBufferGetWidth(source)
            let height = CVPixelBufferGetHeight(source)
            let size = quarterTurns % 2 == 1 ? (height, width) : (width, height)
            let key = "\(size.0)x\(size.1)"
            if rotatedPools[key] == nil {
                var pool: CVPixelBufferPool?
                CVPixelBufferPoolCreate(nil, nil, [
                    kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
                    kCVPixelBufferWidthKey: size.0,
                    kCVPixelBufferHeightKey: size.1,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                ] as CFDictionary, &pool)
                rotatedPools[key] = pool
            }
            if rotations[quarterTurns] == nil {
                var session: VTPixelRotationSession?
                VTPixelRotationSessionCreate(kCFAllocatorDefault, &session)
                if let session {
                    let rotation: CFString = switch quarterTurns {
                    case 1: kVTRotation_CW90
                    case 2: kVTRotation_180
                    default: kVTRotation_CCW90
                    }
                    VTSessionSetProperty(session, key: kVTPixelRotationPropertyKey_Rotation, value: rotation)
                }
                rotations[quarterTurns] = session
            }
            var destination: CVPixelBuffer?
            guard let pool = rotatedPools[key], let session = rotations[quarterTurns],
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &destination) == kCVReturnSuccess,
                  let destination,
                  VTPixelRotationSessionRotateImage(session, source, destination) == noErr
            else {
                throw TrailError(code: .internal, message: "A video frame could not be turned upright.")
            }
            return destination
        }

        func invalidate() {
            VTPixelTransferSessionInvalidate(transfer)
            for session in rotations.values { VTPixelRotationSessionInvalidate(session) }
        }
    }
}
#endif
