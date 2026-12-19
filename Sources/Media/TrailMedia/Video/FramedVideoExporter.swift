import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo

/// Draws the panel in its device frame at each screen update, gesture and turn.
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
        timing: VideoExportTiming = .init(),
        to url: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await VideoExportQueue.run {
            try await write(video: video, art: art, style: style, codec: codec, timing: timing, to: url, progress: progress)
        }
    }

    private static func write(
        video: VideoSource,
        art: DeviceShellArt,
        style: CaptureStyle,
        codec: VideoCodec,
        timing: VideoExportTiming = .init(),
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
            durationNanoseconds: VideoSource.nanoseconds(durationMilliseconds),
            captions: video.captions
        )
        let duration = timing.outputDuration ?? VideoSource.nanoseconds(durationMilliseconds)
        let parts = timing.subtitles(renderer.captionParts)
        let redraws = VideoRedrawSchedule(
            captions: parts,
            animations: timeline.turnWindows + (style.showsTouches ? timeline.touchWindows : []),
            timing: timing
        )
        let space = CGColorSpace(name: CGColorSpace.sRGB)
        _ = try await VideoExportWriter.write(
            video: video, canvas: renderer.canvas, codec: codec, layout: .framed, duration: duration,
            timing: timing, redraws: redraws, subtitles: parts, to: url, progress: progress
        ) { picture, pool in
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
                throw Failure.writer("buffer")
            }
            let visible = CGSize(width: picture.segment.width, height: picture.segment.height)
            let screen = VideoCompositor.screen(picture.panel, visibleSize: visible)
            let image = renderer.image(screen: screen, at: picture.sourceTime)
            CaptureFrameRenderer.context.render(
                image, to: buffer, bounds: CGRect(origin: .zero, size: renderer.canvas), colorSpace: space
            )
            return buffer
        }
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
