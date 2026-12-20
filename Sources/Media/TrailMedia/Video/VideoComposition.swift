import AVFoundation
import CoreImage
import TrailVideoTiming

/// A single-display video as one movie: its segments laid end to end at their start times on one
/// track, played through `VideoCompositor` at a constant frame rate so turns and touches animate
/// even where the screen stood still. The inspector plays it; the export reads it. Without a
/// renderer it is the raw screen, with the video's captions drawn on it when it has some. With a
/// time map (`VideoSource.timeMap`) every track plays edited, and each picture is drawn for the
/// source instant it shows.
public struct VideoComposition {
    public static let framesPerSecond: Int32 = 30
    /// The join of two segments of a continuous recording is shorter than this.
    private static let longestSeam = CMTime(value: 1, timescale: 10)

    public let asset: AVComposition
    public let videoComposition: AVVideoComposition?
    public let duration: CMTime
    private let trackID: CMPersistentTrackID

    public static func make(video: VideoSource, renderer: CaptureFrameRenderer?) async throws -> VideoComposition {
        let folder = video.folder
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw FramedVideoExporter.Failure.noMedia }
        // A track does not keep its asset alive.
        var previous: (asset: AVURLAsset, track: AVAssetTrack, end: CMTime)?
        for (index, segment) in video.segments.sorted(by: { $0.startMilliseconds < $1.startMilliseconds }).enumerated() {
            let asset = AVURLAsset(url: folder.appendingPathComponent(segment.file))
            guard let source = try await asset.loadTracks(withMediaType: .video).first else { continue }
            let range = try await source.load(.timeRange)
            // A segment's file runs on the video's clock and opens on a black picture before its
            // first real one, which lands just after `startMilliseconds` (the writer rounds times
            // to 1/600 s): it plays from there, and the first segment holds that picture from
            // zero so the movie never opens black.
            let first = CMTime(value: CMTimeValue(segment.startMilliseconds) + 2, timescale: 1_000)
            guard first < range.end else { continue }
            let sliver = CMTime(value: 1, timescale: 1_000)
            if index == 0 {
                try track.insertTimeRange(CMTimeRange(start: first, duration: sliver), of: source, at: .zero)
                track.scaleTimeRange(CMTimeRange(start: .zero, duration: sliver), toDuration: first)
            }
            // A stretch nobody recorded (the device's connection was replaced mid-video) holds the last picture
            // before it: left empty it would play black.
            if let previous, first - track.timeRange.end > longestSeam {
                let end = track.timeRange.end
                let last = CMTimeRange(start: previous.end - sliver, duration: sliver)
                try track.insertTimeRange(last, of: previous.track, at: end)
                track.scaleTimeRange(CMTimeRange(start: end, duration: sliver), toDuration: first - end)
            }
            try track.insertTimeRange(CMTimeRange(start: first, end: range.end), of: source, at: first)
            previous = (asset, source, range.end)
        }
        guard !track.segments.isEmpty else { throw FramedVideoExporter.Failure.noMedia }
        // The recorder ends each segment on its last picture at the stop, so the track already
        // runs the video's length; an empty stretch would play black.
        let sourceDuration = track.timeRange.end
        // The device's sound plays on the same timeline, cut at the video's end. A sound that
        // cannot be read is left out; the video still plays.
        if let audio = video.audio {
            do {
                try await VideoAudio.insert(
                    file: folder.appendingPathComponent(audio.file),
                    startNanoseconds: UInt64(max(0, audio.startMilliseconds)) * 1_000_000,
                    before: sourceDuration,
                    into: composition
                )
            } catch {
                MediaLog.render.debug(
                    "Video composition without sound file=\(audio.file, privacy: .private) error=\(error: error)"
                )
            }
        }
        video.timeMap?.apply(to: composition)
        let duration = video.timeMap == nil ? sourceDuration : track.timeRange.end
        let visibleSize = video.segments.min(by: { $0.startMilliseconds < $1.startMilliseconds })
            .map { CGSize(width: $0.width, height: $0.height) }
        let drawing: AVVideoComposition? = if let renderer {
            videoComposition(
                trackID: track.trackID, renderer: renderer, duration: duration, visibleSize: visibleSize,
                timeMap: video.timeMap
            )
        } else if let visibleSize, let captions = VideoCaptionStrips(captions: video.captions, canvas: visibleSize) {
            plainComposition(trackID: track.trackID, captions: captions, duration: duration, timeMap: video.timeMap)
        } else {
            nil
        }
        return VideoComposition(
            asset: composition,
            videoComposition: drawing,
            duration: duration,
            trackID: track.trackID,
            visibleSize: visibleSize,
            timeMap: video.timeMap
        )
    }

    private let visibleSize: CGSize?
    /// How the movie's time maps to the recording's; nil when it plays as recorded.
    public let timeMap: VideoTimeMap?

    /// The same movie drawn another way (a new background, the touches off): the player swaps it
    /// in place.
    public func restyled(_ renderer: CaptureFrameRenderer) -> AVVideoComposition {
        Self.videoComposition(
            trackID: trackID, renderer: renderer, duration: duration, visibleSize: visibleSize, timeMap: timeMap
        )
    }

    /// The raw screen at its visible size with the captions over it.
    private static func plainComposition(
        trackID: CMPersistentTrackID,
        captions: VideoCaptionStrips,
        duration: CMTime,
        timeMap: VideoTimeMap?
    ) -> AVVideoComposition {
        AVVideoComposition(configuration: .init(
            customVideoCompositorClass: VideoCompositor.self,
            frameDuration: CMTime(value: 1, timescale: framesPerSecond),
            instructions: [VideoCompositionInstruction(
                trackID: trackID,
                timeRange: CMTimeRange(start: .zero, duration: duration),
                captions: captions,
                timeMap: timeMap
            )],
            renderSize: captions.canvas
        ))
    }

    private static func videoComposition(
        trackID: CMPersistentTrackID,
        renderer: CaptureFrameRenderer,
        duration: CMTime,
        visibleSize: CGSize?,
        timeMap: VideoTimeMap?
    ) -> AVVideoComposition {
        AVVideoComposition(configuration: .init(
            customVideoCompositorClass: VideoCompositor.self,
            frameDuration: CMTime(value: 1, timescale: framesPerSecond),
            instructions: [VideoCompositionInstruction(
                trackID: trackID,
                timeRange: CMTimeRange(start: .zero, duration: duration),
                renderer: renderer,
                visibleSize: visibleSize,
                timeMap: timeMap
            )],
            renderSize: renderer.canvas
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
    /// Turns the movie's time into the recording's, which the renderer and the captions draw on.
    public let timeMap: VideoTimeMap?

    public init(
        trackID: CMPersistentTrackID,
        timeRange: CMTimeRange,
        renderer: CaptureFrameRenderer,
        visibleSize: CGSize? = nil,
        timeMap: VideoTimeMap? = nil
    ) {
        self.trackID = trackID
        self.timeRange = timeRange
        self.renderer = renderer
        self.visibleSize = visibleSize
        self.timeMap = timeMap
        captions = nil
        requiredSourceTrackIDs = [NSNumber(value: trackID)]
    }

    /// The raw screen at `captions.canvas`, with the captions over it.
    public init(
        trackID: CMPersistentTrackID, timeRange: CMTimeRange, captions: VideoCaptionStrips, timeMap: VideoTimeMap? = nil
    ) {
        self.trackID = trackID
        self.timeRange = timeRange
        self.timeMap = timeMap
        renderer = nil
        visibleSize = captions.canvas
        self.captions = captions
        requiredSourceTrackIDs = [NSNumber(value: trackID)]
    }

    /// The picture's size.
    var canvas: CGSize { renderer?.canvas ?? captions?.canvas ?? .zero }

    /// The picture at `t` (nanoseconds) from the decoded screen.
    func image(screen: CIImage?, at t: UInt64) -> CIImage {
        if let renderer { return renderer.image(screen: screen, at: t) }
        let bounds = CGRect(origin: .zero, size: canvas)
        let black = CIImage(color: .black).cropped(to: bounds)
        let picture = screen.map { Self.fitted($0, in: canvas).composited(over: black).cropped(to: bounds) } ?? black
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

    public func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = request.videoCompositionInstruction as? VideoCompositionInstruction else {
            request.finish(with: FramedVideoExporter.Failure.writer("instruction"))
            return
        }
        let t = instruction.timeMap?.sourceNanoseconds(request.compositionTime)
            ?? UInt64(max(0, request.compositionTime.seconds) * 1_000_000_000)
        let screen = request.sourceReadOnlyPixelBuffer(byTrackID: instruction.trackID)?
            .withUnsafeBuffer { buffer -> CIImage in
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
                if let visible = instruction.visibleSize,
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
            }
            request.finish(withComposedPixelBuffer: CVReadOnlyPixelBuffer(output))
        } catch {
            MediaLog.render.debug("Video composition frame failed error=\(error: error)")
            request.finish(with: error)
        }
    }
}
