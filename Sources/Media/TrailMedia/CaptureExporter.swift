import AVFoundation
import CoreGraphics
import CoreImage
import Foundation

/// Every picture a Capture leaves as: its preview (what a gallery shows: the first picture in the
/// device's frame, transparent around it) and its exports, framed or not. The daemon and the
/// desktop draw them with this.
public enum CaptureExporter {
    public enum Failure: Error, LocalizedError, Equatable {
        case noFrame
        case notDrawn
        case unframedFoldableVideo
        /// The device's 3D model is not on this Mac (the iPhone Duo's is Apple's, inside Xcode 27;
        /// the Pixel Fold's is built from its AVD skin), or the device has none; it never travels
        /// with a Capture.
        case noFoldModel

        public var errorDescription: String? {
            switch self {
            case .noFrame: "The device's frame is not available for this Capture."
            case .notDrawn: "The Capture could not be drawn."
            case .unframedFoldableVideo: "A foldable's video exports only with its 3D device."
            case .noFoldModel: "The device's 3D model is not on this Mac (the iPhone Duo's ships with Xcode 27; an Android fold's art is its emulator skin, or Trail downloads it the first time the device is shown)."
            }
        }
    }

    /// Whether this Mac can draw `model` in 3D (the Duo: the active Xcode carries Apple's model;
    /// an Android fold: its skin art is in the SDK or Trail downloaded it). A foldable without a
    /// model never can.
    public static func canDrawFold(_ model: FoldDeviceModel?) async -> Bool {
        guard let model else { return false }
        return await model.isAvailable()
    }

    /// The gallery's look: no background, a little room, no touches.
    public static let previewStyle = CaptureStyle(background: .none, padding: 0.03, showsTouches: false)

    // MARK: Image

    /// The image in its device frame; nil without what it needs (a 2D shell, or the 3D model).
    @MainActor
    public static func framedImage(_ scene: CaptureImageScene, shell: DeviceShell?, style: CaptureStyle) async -> CGImage? {
        if scene.foldPanel != nil {
            // A foldable without its own model is never drawn on another's.
            guard let model = scene.foldModel else { return nil }
            return await SharedFoldRenderer.with(model) { renderer in
                await CaptureImageRenderer.framedFold(scene, renderer: renderer, style: style)
            }
        }
        guard let shell else { return nil }
        return CaptureImageRenderer.framed(scene, shell: shell, style: style)
    }

    /// Writes the image as PNG: in its device frame, or the screen upright as drawn.
    @MainActor
    public static func exportImage(
        _ scene: CaptureImageScene,
        shell: DeviceShell?,
        framed: Bool,
        style: CaptureStyle,
        to url: URL
    ) async throws -> CGSize {
        let image: CGImage
        if framed {
            if scene.foldPanel != nil {
                guard scene.foldModel != nil else { throw Failure.noFoldModel }
            } else if shell == nil {
                throw Failure.noFrame
            }
            guard let drawn = await framedImage(scene, shell: shell, style: style) else { throw Failure.notDrawn }
            image = drawn
        } else {
            image = scene.screen
        }
        guard let png = CaptureImageRenderer.png(image) else { throw Failure.notDrawn }
        try png.write(to: url, options: .atomic)
        return CGSize(width: image.width, height: image.height)
    }

    // MARK: Video

    /// The video's first picture in its device frame (3D for a foldable).
    @MainActor
    public static func videoPreview(_ video: VideoSource, shell: DeviceShell?) async -> CGImage? {
        let timeline = VideoTimeline.read(video.timelineURL)
        if timeline.foldable || Set(video.segments.map(\.panel)).count > 1 {
            guard let model = video.foldModel,
                  let device = await SharedFoldRenderer.with(model, { renderer in
                await FoldVideoExporter.still(video: video, renderer: renderer, side: 900)
            }) else { return nil }
            return CaptureImageRenderer.place(device, style: previewStyle)
        }
        guard let segment = video.segments.min(by: { $0.startMilliseconds < $1.startMilliseconds }) else {
            return nil
        }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video.folder.appendingPathComponent(segment.file)))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        do {
            // The segment opens on a black picture; its first real one lands just after its start.
            let (rawScreen, _) = try await generator.image(at: CMTime(value: CMTimeValue(segment.startMilliseconds + 2), timescale: 1_000))
            // Encoder padding (e.g., physical iPhone HEVC 1216×2656 for a 1206×2622 screen) sits
            // on the right and bottom; crop to the visible screen when present.
            let screen: CGImage = if segment.width > 0, segment.height > 0,
                                     segment.width <= rawScreen.width, segment.height <= rawScreen.height,
                                     segment.width < rawScreen.width || segment.height < rawScreen.height,
                                     let cropped = rawScreen.cropping(to: CGRect(x: 0, y: 0, width: segment.width, height: segment.height))
            {
                cropped
            } else {
                rawScreen
            }
            guard let shell,
                  let art = DeviceShellArt.render(shell: shell, displayPixels: CGSize(width: segment.width, height: segment.height))
            else {
                // No device shell (such as a physical Android without frame art): keep the bare
                // screen so the gallery and Quick Look still show the real first picture.
                return screen
            }
            let renderer = CaptureFrameRenderer(
                art: art,
                timeline: timeline,
                style: previewStyle,
                durationNanoseconds: UInt64(video.durationMilliseconds ?? 0) * 1_000_000
            )
            return renderer.cgImage(screen: CIImage(cgImage: screen), at: 0)
        } catch {
            MediaLog.render.debug("Video preview not drawn error=\(error: error)")
            return nil
        }
    }

    /// Writes the video in its device frame (3D for a foldable) as MP4.
    @MainActor
    public static func exportFramedVideo(
        _ video: VideoSource,
        shell: DeviceShell?,
        style: CaptureStyle,
        codec: VideoCodec,
        timing: VideoExportTiming = .init(),
        to url: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let timeline = VideoTimeline.read(video.timelineURL)
        if timeline.foldable || Set(video.segments.map(\.panel)).count > 1 {
            guard let model = video.foldModel, await canDrawFold(model) else { throw Failure.noFoldModel }
            try await FoldVideoExporter.export(video: video, model: model, style: style, codec: codec, timing: timing, to: url, progress: progress)
            return
        }
        guard let shell,
              let segment = video.segments.min(by: { $0.startMilliseconds < $1.startMilliseconds }),
              let art = DeviceShellArt.render(shell: shell, displayPixels: CGSize(width: segment.width, height: segment.height))
        else { throw Failure.noFrame }
        try await FramedVideoExporter.export(video: video, art: art, style: style, codec: codec, timing: timing, to: url, progress: progress)
    }
}
