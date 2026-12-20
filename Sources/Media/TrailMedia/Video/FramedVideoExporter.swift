import AVFoundation
import CoreGraphics
import CoreVideo

/// Exports a single-display video in its device frame: the video's composition, read one picture at
/// a time and written to the file, so memory stays flat; the GPU draws, the hardware encodes.
public enum FramedVideoExporter {
    public enum Failure: Error, LocalizedError {
        case foldable
        case noMedia
        case writer(String)

        public var errorDescription: String? {
            switch self {
            case .foldable: "A foldable's video exports only with its 3D device."
            case .noMedia: "The video has no recorded frames."
            case let .writer(reason): "The export failed: \(reason)"
            }
        }
    }

    public static func export(
        video: VideoSource,
        art: DeviceShellArt,
        style: CaptureStyle,
        codec: VideoCodec,
        to url: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await VideoExportQueue.run {
            try await write(video: video, art: art, style: style, codec: codec, to: url, progress: progress)
        }
    }

    private static func write(
        video: VideoSource,
        art: DeviceShellArt,
        style: CaptureStyle,
        codec: VideoCodec,
        to url: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let timeline = VideoTimeline.read(video.timelineURL)
        guard !timeline.foldable, Set(video.segments.map(\.panel)).count <= 1 else { throw Failure.foldable }
        guard !video.segments.isEmpty, let durationMilliseconds = video.durationMilliseconds else { throw Failure.noMedia }
        let renderer = CaptureFrameRenderer(
            art: art,
            timeline: timeline,
            style: style,
            durationNanoseconds: UInt64(durationMilliseconds) * 1_000_000,
            captions: video.captions
        )
        let composition = try await VideoComposition.make(video: video, renderer: renderer)
        let canvas = renderer.canvas

        let reader = try AVAssetReader(asset: composition.asset)
        let tracks = try await composition.asset.loadTracks(withMediaType: .video)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        output.videoComposition = composition.videoComposition
        guard reader.canAdd(output) else { throw Failure.writer("reader") }
        reader.add(output)

        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let codecType: AVVideoCodecType = codec == .h264 ? .h264 : .hevc
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: Int(canvas.width),
            AVVideoHeightKey: Int(canvas.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: VideoBitRate.average(canvas, preview: false),
            ],
        ])
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw Failure.writer("input") }
        writer.add(input)
        // The device's sound, if the video has it; one that cannot be used is left out.
        let audio: VideoAudioTrackWriter?
        if let source = video.audio, let url = video.audioURL {
            audio = await VideoAudioTrackWriter.attach(
                file: url,
                startNanoseconds: UInt64(max(0, source.startMilliseconds)) * 1_000_000,
                endNanoseconds: composition.timeMap?.duration
                    ?? UInt64(max(0, composition.duration.seconds) * 1_000_000_000),
                timeMap: composition.timeMap,
                to: writer
            )
        } else {
            audio = nil
        }
        // What the screen reader said, drawn on the picture above and as a subtitle track the player offers.
        let subtitles = VideoCaptionTrackWriter.attach(
            composition.timeMap?.captions(renderer.captionParts) ?? renderer.captionParts,
            duration: composition.duration.seconds,
            to: writer
        )
        guard reader.startReading() else {
            audio?.cancel()
            throw Failure.writer(String(describing: reader.error))
        }
        guard writer.startWriting() else {
            audio?.cancel()
            reader.cancelReading()
            throw Failure.writer(String(describing: writer.error))
        }
        writer.startSession(atSourceTime: .zero)

        let seconds = composition.duration.seconds
        var written = 0
        do {
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                let time = CMSampleBufferGetPresentationTimeStamp(sample)
                let ahead = time + CMTime(seconds: 1, preferredTimescale: 600)
                while !input.isReadyForMoreMediaData {
                    audio?.pump(upTo: ahead)
                    subtitles?.pump()
                    try await Task.sleep(for: .milliseconds(5))
                }
                guard input.append(sample) else { throw Failure.writer(String(describing: writer.error)) }
                audio?.pump(upTo: ahead)
                subtitles?.pump()
                written += 1
                if written % 15 == 0, seconds > 0 {
                    progress(min(1, CMSampleBufferGetPresentationTimeStamp(sample).seconds / seconds))
                }
            }
            if reader.status == .failed { throw Failure.writer(String(describing: reader.error)) }
            input.markAsFinished()
            try await audio?.drain(alongside: subtitles)
            try await subtitles?.drain()
        } catch {
            audio?.cancel()
            subtitles?.cancel()
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
        writer.endSession(atSourceTime: composition.duration)
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure.writer(String(describing: writer.error)) }
        progress(1)
    }

    /// A point as the interface draws it (upright, 0...1) in the panel's native buffer: the hub
    /// turned the buffer `turns` clockwise to stand it up, so this turns back.
    public static func native(x: Double, y: Double, undoing turns: Int) -> CGPoint {
        var point = CGPoint(x: x, y: y)
        for _ in 0 ..< (turns % 4) {
            // Counterclockwise quarter turn of the unit square.
            point = CGPoint(x: point.y, y: 1 - point.x)
        }
        return point
    }
}
