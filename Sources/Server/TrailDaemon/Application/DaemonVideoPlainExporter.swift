import Foundation
import TrailRuntime

enum DaemonVideoCodec: String, Codable, Sendable, Hashable, CaseIterable {
    case hevc
    case h264
}

/// A video made from a stopped video.
struct DaemonVideoExport: Sendable, Hashable {
    let captureID: String
    let file: URL
    let width: Int
    let height: Int
    let codec: DaemonVideoCodec
    let durationNanoseconds: UInt64
    let frames: UInt64
    let byteCount: UInt64
}

/// The video's timeline as the export reads it: the turn that brings the lit panel upright, over
/// time, and whether the device folds.
struct DaemonVideoTimelineReading: Sendable {
    struct Turn: Sendable, Hashable {
        let t: UInt64
        let quarterTurns: Int
    }

    let turns: [Turn]
    let foldable: Bool

    static func read(_ url: URL, rotateByHeldOrientation: Bool = false) -> DaemonVideoTimelineReading {
        let decoder = JSONDecoder()
        var turns: [Turn] = []
        var foldable = false
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            TrailLogger(.daemon, "captures").debug(
                "Video timeline unreadable; exporting without turns",
                ["error.type": .type(of: error)]
            )
            return DaemonVideoTimelineReading(turns: [], foldable: false)
        }
        for line in text.split(separator: "\n") {
            // A line cut by a crash is the only one that can fail; the rest still count.
            guard let event = try? decoder.decode(ScreenVideoEvent.self, from: Data(line.utf8)),
                  event.kind == .geometry
            else { continue }
            if event.geometry?.display?.isFoldable == true { foldable = true }
            if rotateByHeldOrientation, let held = event.geometry?.devicePhysicalOrientation {
                // A physical iPhone records its native portrait panel: the held orientation is
                // what stands the picture upright. Lying flat (or unknown) keeps the turn in force.
                if let heldTurns = Self.heldQuarterTurns(held) {
                    turns.append(Turn(t: event.t, quarterTurns: heldTurns))
                }
            } else if let quarterTurns = event.uprightQuarterTurns {
                turns.append(Turn(t: event.t, quarterTurns: ((quarterTurns % 4) + 4) % 4))
            }
        }
        return DaemonVideoTimelineReading(turns: turns.sorted { $0.t < $1.t }, foldable: foldable)
    }

    private static func heldQuarterTurns(_ orientation: DevicePhysicalOrientation) -> Int? {
        switch orientation {
        case .portrait: 0
        case .landscapeRight: 1
        case .portraitUpsideDown: 2
        case .landscapeLeft: 3
        case .faceUp, .faceDown, .unknown: nil
        }
    }

    /// The turn in force at `t` (none before the first geometry).
    func quarterTurns(at t: UInt64) -> Int {
        turns.last(where: { $0.t <= t })?.quarterTurns ?? 0
    }
}

#if canImport(AVFoundation)
import AVFoundation
import CoreMedia
import CoreVideo
import TrailMedia
import TrailVideoTiming
import VideoToolbox

/// Exports a single-display video without frame: the screen upright as the interface draws it.
/// The canvas takes the orientation the video spent most time in; a stretch in the other one is
/// fitted inside it (letterboxed) and a turn cuts straight. One frame at a time from reader to
/// writer, so memory does not grow with the video's length. A foldable exports only in 3D.
///
/// What the screen reader said is drawn at the bottom of the picture (`VideoCaptionStrips`) and
/// written as a subtitle track. The screen sends a picture only when it changes, so where a caption
/// comes or goes on a still screen the last picture is written again with it.
enum DaemonVideoPlainExporter {
    private static let logger = TrailLogger(.daemon, "captures")

    static func export(
        captureID: String,
        video: DaemonCaptureManifest.Video,
        directory: URL,
        codec: DaemonVideoCodec,
        rotateByHeldOrientation: Bool = false,
        captions: [VideoCaption] = [],
        timeMap: VideoTimeMap? = nil,
        to file: URL,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> DaemonVideoExport {
        try await VideoExportQueue.run {
            try Task.checkCancellation()
            return try await write(
                captureID: captureID,
                video: video,
                directory: directory,
                codec: codec,
                rotateByHeldOrientation: rotateByHeldOrientation,
                captions: captions,
                timeMap: timeMap.flatMap { $0.edits.isEmpty ? nil : $0 },
                to: file,
                progress: progress
            )
        }
    }

    private static func write(
        captureID: String,
        video: DaemonCaptureManifest.Video,
        directory: URL,
        codec: DaemonVideoCodec,
        rotateByHeldOrientation: Bool,
        captions: [VideoCaption],
        timeMap: VideoTimeMap?,
        to file: URL,
        progress: @Sendable (Double) -> Void
    ) async throws -> DaemonVideoExport {
        let timeline = DaemonVideoTimelineReading.read(
            directory.appendingPathComponent(video.timeline),
            rotateByHeldOrientation: rotateByHeldOrientation
        )
        let panels = Set(video.segments.map(\.panel))
        guard !timeline.foldable, panels.count <= 1 else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "A foldable's video exports only with its 3D device, not without frame.",
                details: [.init(key: "captureId", value: captureID)]
            )
        }
        let segments = video.segments.sorted { $0.startNanoseconds < $1.startNanoseconds }
        guard !segments.isEmpty, let sourceDuration = video.durationNanoseconds else {
            throw TrailError(
                code: .invalidArgument,
                message: "The video has no recorded frames to export.",
                details: [.init(key: "captureId", value: captureID)]
            )
        }
        let canvas = canvasSize(segments: segments, timeline: timeline, duration: sourceDuration)
        // The movie runs on the edited clock: a picture inside a removed stretch is left out (the
        // stretch is still, so the picture before it stays right), one inside a sped-up stretch
        // plays sooner.
        let duration = timeMap?.outputDuration ?? sourceDuration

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
                endNanoseconds: sourceDuration,
                timeMap: timeMap,
                to: writer
            )
        } else {
            audio = nil
        }
        // What the screen reader said, drawn on the picture and as a subtitle track the player offers.
        let strips = VideoCaptionStrips(
            captions: timeMap?.captions(captions) ?? captions,
            canvas: CGSize(width: canvas.width, height: canvas.height)
        )
        let changes = changeTimes(strips)
        var nextChange = 0
        let subtitles = VideoCaptionTrackWriter.attach(strips?.captions ?? [], duration: Double(duration) / 1e9, to: writer)
        guard writer.startWriting() else {
            audio?.cancel()
            throw writer.error ?? TrailError(code: .internal, message: "The export file could not be opened.")
        }
        writer.startSession(atSourceTime: .zero)

        var transform = try Transform(canvas: canvas)
        defer { transform.invalidate() }
        var frames: UInt64 = 0
        var lastTime = CMTime.invalid
        /// The last picture as the screen showed it, without a caption.
        var lastPicture: CVPixelBuffer?
        let end = CMTime(value: CMTimeValue(duration), timescale: 1_000_000_000)
        do {
            for segment in segments {
                try Task.checkCancellation()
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
                    try Task.checkCancellation()
                    guard let source = CMSampleBufferGetImageBuffer(sample) else { continue }
                    let recorded = CMSampleBufferGetPresentationTimeStamp(sample)
                    let at = UInt64(max(0, CMTimeGetSeconds(recorded)) * 1_000_000_000)
                    let time: CMTime
                    if let timeMap {
                        guard let output = timeMap.outputTime(min(at, timeMap.duration)) else { continue }
                        time = CMTime(value: CMTimeValue(clamping: output), timescale: 1_000_000_000)
                    } else {
                        time = recorded
                    }
                    guard !lastTime.isValid || time > lastTime else { continue }
                    guard let pool = adaptor.pixelBufferPool else {
                        throw writer.error ?? TrailError(code: .internal, message: "The export writer has no pixel pool.")
                    }
                    let picture = try transform.upright(
                        source,
                        visibleSize: segment.pixelSize,
                        quarterTurns: timeline.quarterTurns(at: at),
                        pool: pool
                    )
                    let ahead = time + CMTime(seconds: 1, preferredTimescale: 600)
                    if let lastPicture, lastTime.isValid {
                        while nextChange < changes.count, changes[nextChange] < time {
                            try Task.checkCancellation()
                            let at = changes[nextChange]
                            nextChange += 1
                            guard at > lastTime else { continue }
                            while !input.isReadyForMoreMediaData {
                                audio?.pump(upTo: ahead)
                                subtitles?.pump()
                                try await Task.sleep(for: .milliseconds(5))
                            }
                            let again = try captioned(lastPicture, at: at, strips: strips, pool: pool)
                            guard adaptor.append(again, withPresentationTime: at) else {
                                throw writer.error ?? TrailError(code: .internal, message: "The export writer refused a frame.")
                            }
                            lastTime = at
                            frames += 1
                        }
                    }
                    while !input.isReadyForMoreMediaData {
                        audio?.pump(upTo: ahead)
                        subtitles?.pump()
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    let shown = try captioned(picture, at: time, strips: strips, pool: pool)
                    guard adaptor.append(shown, withPresentationTime: time) else {
                        throw writer.error ?? TrailError(code: .internal, message: "The export writer refused a frame.")
                    }
                    audio?.pump(upTo: ahead)
                    subtitles?.pump()
                    lastTime = time
                    lastPicture = picture
                    frames += 1
                    if duration > 0 { progress(time.seconds / end.seconds) }
                }
                if reader.status == .failed {
                    throw reader.error ?? TrailError(code: .internal, message: "A video segment stopped reading.")
                }
            }
            // The writer gives the last sample no duration up to the end: the last picture is
            // drawn again just before it, so the export lasts as long as the video.
            let closing = CMTimeSubtract(end, CMTime(value: 1, timescale: 1_000))
            if let lastPicture, lastTime.isValid, closing > lastTime {
                guard let pool = adaptor.pixelBufferPool else {
                    throw writer.error ?? TrailError(code: .internal, message: "The export writer has no pixel pool.")
                }
                // A caption that comes or goes after the screen's last change, then the closing picture.
                let times = changes.filter { $0 > lastTime && $0 < closing } + [closing]
                for at in times {
                    try Task.checkCancellation()
                    while !input.isReadyForMoreMediaData {
                        audio?.pump(upTo: end)
                        subtitles?.pump()
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    let again = try captioned(lastPicture, at: at, strips: strips, pool: pool)
                    guard adaptor.append(again, withPresentationTime: at) else { break }
                    lastTime = at
                }
            }
            input.markAsFinished()
            try await audio?.drain(alongside: subtitles)
            try await subtitles?.drain()
        } catch {
            audio?.cancel()
            subtitles?.cancel()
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

    /// When the drawn caption changes, in whole milliseconds and in order. Rounded up, so the picture
    /// written at each one is past the change and shows what comes after it, never what came before.
    private static func changeTimes(_ strips: VideoCaptionStrips?) -> [CMTime] {
        let milliseconds = Set((strips?.changes ?? []).map { CMTimeValue(($0 * 1_000).rounded(.up)) })
        return milliseconds.sorted().map { CMTime(value: $0, timescale: 1_000) }
    }

    /// `picture` with the caption said at `time` drawn on a copy, so `picture` stays as the screen
    /// showed it; `picture` itself while nothing is said.
    private static func captioned(
        _ picture: CVPixelBuffer,
        at time: CMTime,
        strips: VideoCaptionStrips?,
        pool: CVPixelBufferPool
    ) throws -> CVPixelBuffer {
        guard let strips, strips.caption(at: time.seconds) != nil else { return picture }
        var copy: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &copy) == kCVReturnSuccess, let copy else {
            throw TrailError(code: .internal, message: "The export pixel pool is exhausted.", retryable: true)
        }
        try copyPixels(from: picture, to: copy)
        strips.draw(at: time.seconds, on: copy)
        return copy
    }

    private static func copyPixels(from source: CVPixelBuffer, to destination: CVPixelBuffer) throws {
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(destination, [])
        defer {
            CVPixelBufferUnlockBaseAddress(destination, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        guard let from = CVPixelBufferGetBaseAddress(source), let to = CVPixelBufferGetBaseAddress(destination) else {
            throw TrailError(code: .internal, message: "A video frame could not be copied to draw its caption.")
        }
        let fromStride = CVPixelBufferGetBytesPerRow(source)
        let toStride = CVPixelBufferGetBytesPerRow(destination)
        let rowBytes = min(fromStride, toStride)
        for row in 0 ..< min(CVPixelBufferGetHeight(source), CVPixelBufferGetHeight(destination)) {
            memcpy(to.advanced(by: row * toStride), from.advanced(by: row * fromStride), rowBytes)
        }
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
#else
enum DaemonVideoPlainExporter {
    static func export(
        captureID: String,
        video: DaemonCaptureManifest.Video,
        directory: URL,
        codec: DaemonVideoCodec,
        rotateByHeldOrientation: Bool = false,
        to file: URL,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> DaemonVideoExport {
        throw TrailError(
            code: .capabilityUnavailable,
            message: "Exporting a video needs AVFoundation, available on macOS only."
        )
    }
}
#endif
