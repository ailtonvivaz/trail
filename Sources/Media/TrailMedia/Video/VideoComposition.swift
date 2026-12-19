import AVFoundation
import CoreImage
import TrailVideoTiming

/// A single-display video as one movie: its segments laid end to end at their start times on one
/// track, played through `VideoCompositor` at a constant frame rate so turns and touches animate
/// in the inspector even where the screen stood still. Exports keep each recorded timestamp. Without a
/// renderer it is the raw screen, with the video's captions drawn on it when it has some.
public struct VideoComposition {
    public static let framesPerSecond: Int32 = 30
    /// The join of two segments of a continuous recording is shorter than this.
    private static let longestSeam = CMTime(value: 1, timescale: 10)

    public let asset: AVComposition
    public let videoComposition: AVVideoComposition?
    public let duration: CMTime
    /// The map actually applied to the asset. Seek with this clock even when
    /// the source revealed an audio track or ended before a requested edit.
    public let timing: VideoExportTiming
    private let trackID: CMPersistentTrackID
    private let segments: [VideoSource.Segment]

    public static func make(
        video: VideoSource, renderer: CaptureFrameRenderer?,
        timing: VideoExportTiming = VideoExportTiming(), plainStyle: CaptureStyle? = nil,
        rotateByHeldOrientation: Bool = false
    ) async throws -> VideoComposition {
        let folder = video.folder
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw FramedVideoExporter.Failure.noMedia }
        // A track does not keep its asset alive.
        var previous: (asset: AVURLAsset, track: AVAssetTrack, last: CMTimeRange)?
        let segments = video.segments.sorted { $0.startNanoseconds < $1.startNanoseconds }
        let sound = try await VideoAudio.source(in: video)
        var complete = true
        for segment in segments {
            let asset = AVURLAsset(url: folder.appendingPathComponent(segment.file))
            guard let source = try await asset.loadTracks(withMediaType: .video).first else {
                complete = false
                continue
            }
            let range = try await source.load(.timeRange)
            // A segment's file runs on the video's clock and opens on a black picture before its
            // first real one, which lands just after `startMilliseconds` (the writer rounds times
            // to 1/600 s): it plays from there, and the first segment holds that picture from
            // zero so the movie never opens black.
            let first = max(range.start, CMTime(value: CMTimeValue(segment.startMilliseconds) + 2, timescale: 1_000))
            guard first < range.end else {
                complete = false
                continue
            }
            let sliver = min(CMTime(value: 1, timescale: 1_000), range.end - first)
            if previous == nil {
                try track.insertTimeRange(CMTimeRange(start: first, duration: sliver), of: source, at: .zero)
                track.scaleTimeRange(CMTimeRange(start: .zero, duration: sliver), toDuration: first)
            }
            // A stretch nobody recorded (the device's connection was replaced mid-video) holds the last picture
            // before it: left empty it would play black.
            if let previous, first - track.timeRange.end > longestSeam {
                let end = track.timeRange.end
                try track.insertTimeRange(previous.last, of: previous.track, at: end)
                track.scaleTimeRange(CMTimeRange(start: end, duration: previous.last.duration), toDuration: first - end)
            }
            try track.insertTimeRange(CMTimeRange(start: first, end: range.end), of: source, at: first)
            previous = (asset, source, CMTimeRange(start: range.end - sliver, duration: sliver))
        }
        guard !track.segments.isEmpty else { throw FramedVideoExporter.Failure.noMedia }
        // The recorder ends each segment on its last picture at the stop, so the track already
        // runs the video's length; an empty stretch would play black.
        let recorded = track.timeRange.end
        // The device's sound plays on the same timeline, cut at the video's end, and takes the
        // same edits as the picture. A sound that cannot be read is left out; the video still
        // plays, at its original timing.
        var soundTrack: AVMutableCompositionTrack?
        if let audio = sound {
            do {
                soundTrack = try await VideoAudio.insert(
                    file: folder.appendingPathComponent(audio.file),
                    startNanoseconds: audio.startNanoseconds,
                    before: recorded,
                    into: composition
                )
            } catch {
                MediaLog.render.debug(
                    "Video composition without sound file=\(audio.file, privacy: .private) error=\(error: error)"
                )
            }
        }
        // Sound inside a segment's own movie was never checked for silence: it keeps its timing.
        let playback = complete && (video.audio != nil || sound == nil)
            ? apply(timing, to: track, sound: soundTrack, hasSound: sound != nil)
            : VideoExportTiming()
        let duration = track.timeRange.end
        let range = CMTimeRange(start: .zero, duration: duration)
        let drawing: AVVideoComposition?
        if let renderer {
            drawing = videoComposition(VideoCompositionInstruction(
                trackID: track.trackID, timeRange: range, segments: segments, timing: playback, renderer: renderer
            ))
        } else if let first = segments.first {
            let plain = plainStyle.map {
                VideoPreviewScreen(
                    timeline: VideoTimeline.read(video.timelineURL), style: $0,
                    rotateByHeldOrientation: rotateByHeldOrientation
                )
            }
            let length = recorded.convertScale(1_000_000_000, method: .roundHalfAwayFromZero)
            let size = plain?.canvas(segments: segments, duration: UInt64(max(0, length.value)))
                ?? CGSize(width: first.width, height: first.height)
            let captions = VideoCaptionStrips(captions: video.captions, canvas: size)
            drawing = plain != nil || captions != nil || !playback.markers.isEmpty
                ? videoComposition(VideoCompositionInstruction(
                    trackID: track.trackID, timeRange: range, segments: segments, timing: playback,
                    visibleSize: size, captions: captions, plain: plain
                ))
                : nil
        } else {
            drawing = nil
        }
        return VideoComposition(
            asset: composition,
            videoComposition: drawing,
            duration: duration,
            timing: playback,
            trackID: track.trackID,
            segments: segments
        )
    }

    /// Edit the in-memory picture and, when there is one, its sound the same way. Later edits
    /// cannot move earlier source boundaries. Recorded sound that could not be laid on the
    /// timeline keeps the original timing: the edits were planned against that sound.
    static func apply(
        _ timing: VideoExportTiming, to track: AVMutableCompositionTrack,
        sound: AVMutableCompositionTrack? = nil, hasSound: Bool
    ) -> VideoExportTiming {
        guard !hasSound || sound != nil, let end = timing.edits.last?.source.upperBound,
              let stop = Int64(exactly: end),
              CMTime(value: stop, timescale: 1_000_000_000) <= track.timeRange.end,
              sound.map({ CMTime(value: stop, timescale: 1_000_000_000) <= $0.timeRange.end }) ?? true,
              timing.outputDuration != 0 else { return VideoExportTiming() }
        applyEdits(timing.edits, to: track)
        if let sound { applyEdits(timing.edits, to: sound) }
        return timing
    }

    /// Removes cuts and scales sped-up stretches on one composition track, last edit first.
    static func applyEdits(_ edits: [VideoTimeMap.Edit], to track: AVMutableCompositionTrack) {
        // The first segment may use a coarse movie timescale. Avoid rounding
        // each later cut to that tick when several sections are removed.
        track.naturalTimeScale = 1_000_000_000
        for edit in edits.reversed() {
            let source = CMTimeRange(
                start: CMTime(value: Int64(edit.source.lowerBound), timescale: 1_000_000_000),
                end: CMTime(value: Int64(edit.source.upperBound), timescale: 1_000_000_000)
            )
            if edit.output.isEmpty {
                track.removeTimeRange(source)
            } else {
                let length = edit.output.upperBound - edit.output.lowerBound
                track.scaleTimeRange(source, toDuration: CMTime(value: Int64(length), timescale: 1_000_000_000))
            }
        }
    }

    /// The same movie drawn another way (a new background, the touches off): the player swaps it
    /// in place.
    public func restyled(_ renderer: CaptureFrameRenderer) -> AVVideoComposition {
        Self.videoComposition(VideoCompositionInstruction(
            trackID: trackID, timeRange: CMTimeRange(start: .zero, duration: duration),
            segments: segments, timing: timing, renderer: renderer
        ))
    }

    private static func videoComposition(_ instruction: VideoCompositionInstruction) -> AVVideoComposition {
        AVVideoComposition(configuration: .init(
            customVideoCompositorClass: VideoCompositor.self,
            frameDuration: CMTime(value: 1, timescale: framesPerSecond),
            instructions: [instruction],
            renderSize: instruction.canvas
        ))
    }
}

/// Carries the renderer (or, for the raw screen, the captions) to the compositor, for the whole
/// movie. Immutable; unchecked only because the protocol's track list is `[NSValue]`.
public final class VideoCompositionInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    public let timeRange: CMTimeRange
    public let enablePostProcessing = false
    public let containsTweening = true
    public let requiredSourceTrackIDs: [NSValue]?
    public let passthroughTrackID = kCMPersistentTrackID_Invalid
    public let trackID: CMPersistentTrackID
    public let renderer: CaptureFrameRenderer?
    public let visibleSize: CGSize?
    /// Drawn over the raw screen when there is no renderer.
    public let captions: VideoCaptionStrips?
    let timing: VideoExportTiming
    let indicators: VideoCaptionStrips?
    private let plain: VideoPreviewScreen?
    private let segments: [VideoSource.Segment]

    public convenience init(
        trackID: CMPersistentTrackID,
        timeRange: CMTimeRange,
        renderer: CaptureFrameRenderer,
        visibleSize: CGSize? = nil
    ) {
        self.init(
            trackID: trackID, timeRange: timeRange, segments: [], timing: .init(),
            renderer: renderer, visibleSize: visibleSize
        )
    }

    /// The raw screen at `captions.canvas`, with the captions over it.
    public convenience init(trackID: CMPersistentTrackID, timeRange: CMTimeRange, captions: VideoCaptionStrips) {
        self.init(
            trackID: trackID, timeRange: timeRange, segments: [], timing: .init(),
            visibleSize: captions.canvas, captions: captions
        )
    }

    init(
        trackID: CMPersistentTrackID, timeRange: CMTimeRange,
        segments: [VideoSource.Segment], timing: VideoExportTiming,
        renderer: CaptureFrameRenderer? = nil, visibleSize: CGSize? = nil,
        captions: VideoCaptionStrips? = nil, plain: VideoPreviewScreen? = nil
    ) {
        self.trackID = trackID
        self.timeRange = timeRange
        self.renderer = renderer
        self.visibleSize = visibleSize ?? segments.first.map { CGSize(width: $0.width, height: $0.height) }
        self.captions = captions
        self.plain = plain
        self.segments = segments
        self.timing = timing
        indicators = VideoCaptionStrips(captions: timing.markers, canvas: renderer?.canvas ?? visibleSize ?? .zero)
        requiredSourceTrackIDs = [NSNumber(value: trackID)]
    }

    /// The picture's size.
    var canvas: CGSize { renderer?.canvas ?? visibleSize ?? .zero }

    func sourceTime(_ output: CMTime) -> UInt64 {
        // A container can round the final sample a fraction past the recording.
        timing.sourceTime(min(output, timing.end(output)))
    }

    func visibleSize(at t: UInt64) -> CGSize? {
        guard let segment = segments.last(where: { $0.startNanoseconds <= t }) ?? segments.first else {
            return visibleSize
        }
        return CGSize(width: segment.width, height: segment.height)
    }

    /// The picture at `t` (nanoseconds) from the decoded screen.
    func image(screen: CIImage?, at t: UInt64) -> CIImage {
        if let renderer { return renderer.image(screen: screen, at: t) }
        let bounds = CGRect(origin: .zero, size: canvas)
        let black = CIImage(color: .black).cropped(to: bounds)
        let picture = screen.map { screen in
            let upright = plain?.upright(screen, at: t) ?? screen
            return Self.fitted(upright, in: canvas).composited(over: black).cropped(to: bounds)
        } ?? black
        return captions?.composite(at: Double(t) / 1e9, over: picture) ?? picture
    }

    /// `screen` whole and centered in `canvas`: a stretch recorded in the other orientation has
    /// another size and is letterboxed, as the export does.
    private static func fitted(_ screen: CIImage, in canvas: CGSize) -> CIImage {
        let extent = screen.extent
        guard extent.width > 0, extent.height > 0 else { return screen }
        let scale = min(canvas.width / extent.width, canvas.height / extent.height)
        return screen
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(
                translationX: (canvas.width - extent.width * scale) / 2,
                y: (canvas.height - extent.height * scale) / 2
            ))
    }
}

/// Draws each picture of a `VideoComposition` with its instruction's renderer, on the GPU.
public final class VideoCompositor: NSObject, AVVideoCompositing, Sendable {
    public let sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA],
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: any Sendable](),
    ]
    public let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA],
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: any Sendable](),
    ]

    public func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    /// The decoder may pad a panel to an encoder block boundary. Both the player and
    /// the variable-rate export draw just the visible screen.
    static func screen(_ buffer: CVPixelBuffer, visibleSize: CGSize?) -> CIImage {
        let image = CIImage(cvPixelBuffer: buffer)
        let clean = CVImageBufferGetCleanRect(buffer)
        if clean.width > 0, clean.height > 0,
           clean.width < image.extent.width || clean.height < image.extent.height
        {
            // `CVImageBufferGetCleanRect` is top-left (y down); `CIImage` is bottom-left (y up).
            let rect = CGRect(
                x: clean.minX,
                y: image.extent.height - clean.maxY,
                width: clean.width,
                height: clean.height
            )
            return image.cropped(to: rect)
        }
        if let visible = visibleSize,
           visible.width > 0, visible.height > 0,
           visible.width <= image.extent.width, visible.height <= image.extent.height,
           visible.width < image.extent.width || visible.height < image.extent.height
        {
            let rect = CGRect(
                x: 0,
                y: image.extent.height - visible.height,
                width: visible.width,
                height: visible.height
            )
            return image.cropped(to: rect)
        }
        return image
    }

    public func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? VideoCompositionInstruction else {
            request.finish(with: FramedVideoExporter.Failure.writer("instruction"))
            return
        }
        let outputTime = request.compositionTime
        let t = instruction.sourceTime(outputTime)
        let screen = request.sourceReadOnlyPixelBuffer(byTrackID: instruction.trackID)?
            .withUnsafeBuffer { buffer -> CIImage in
                Self.screen(buffer, visibleSize: instruction.visibleSize(at: t))
            }
        let image = instruction.image(screen: screen, at: t)
        do {
            let output = try request.renderContext.makeMutablePixelBuffer()
            output.withUnsafeBuffer { buffer in
                CaptureFrameRenderer.context.render(
                    image,
                    to: buffer,
                    bounds: CGRect(origin: .zero, size: instruction.canvas),
                    colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
                )
                instruction.indicators?.draw(at: outputTime.seconds, on: buffer, inCorner: true)
            }
            request.finish(withComposedPixelBuffer: CVReadOnlyPixelBuffer(output))
        } catch {
            MediaLog.render.debug("Video composition frame failed error=\(error: error)")
            request.finish(with: error)
        }
    }
}
