#if !canImport(TrailMedia)
import Foundation
import TrailCaptureFrame
import TrailRuntime
import TrailScreenRecording

/// A Capture's exports where TrailMedia is absent (Linux): the screen alone, or the picture in its
/// device frame drawn with cairo (`CaptureFrameCairo`), measured as the Mac measures it.
enum DaemonCaptureMedia {
    private static let logger = TrailLogger(.daemon, "captures")

    /// An image, or a video in its device's frame, written to `file`. A video without its frame
    /// never comes here (`DaemonVideoPlainExporter`).
    static func export(
        _ manifest: DaemonCaptureManifest,
        folder: URL,
        options: DaemonCaptureExportOptions,
        to file: URL
    ) async throws -> DaemonCaptureExport {
        switch manifest.kind {
        case .image:
            guard options.framed else {
                return try DaemonImagePlainExporter.export(manifest, folder: folder, to: file)
            }
            return try exportFramedImage(manifest, folder: folder, options: options, to: file)
        case .video:
            return try exportFramedVideo(manifest, folder: folder, options: options, to: file)
        }
    }

    /// A single-display video in its 2D device frame, re-encoded as H.264 (`FramedVideoExport`).
    private static func exportFramedVideo(
        _ manifest: DaemonCaptureManifest,
        folder: URL,
        options: DaemonCaptureExportOptions,
        to file: URL
    ) throws -> DaemonCaptureExport {
        guard let video = manifest.video, !video.segments.isEmpty, let duration = video.durationNanoseconds else {
            throw TrailError(code: .invalidArgument, message: "The video has no recorded frames to export.")
        }
        if options.codec == .hevc {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "A framed video exports as H.264 off the Mac; ask for codec h264.",
                details: [.init(key: "reason", value: "hevc_export_unavailable")]
            )
        }
        if manifest.device.foldable || Set(video.segments.map(\.panel)).count > 1 {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "A foldable's video exports only with its 3D device, which a Mac draws; export it without a frame (framed false).",
                details: [.init(key: "reason", value: "fold_model_missing")]
            )
        }
        guard let shell = DaemonCaptureFrameInputs.shell(manifest, folder: folder) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The device's frame is not available for this Capture.",
                details: [.init(key: "reason", value: "frame_missing")]
            )
        }
        let result = try FramedVideoExport.export(
            segments: video.segments.map {
                FramedVideoExport.Segment(
                    file: folder.appendingPathComponent($0.file),
                    startNanoseconds: $0.startNanoseconds,
                    width: $0.pixelSize.width,
                    height: $0.pixelSize.height
                )
            },
            durationNanoseconds: duration,
            timeline: CaptureTimeline.read(folder.appendingPathComponent(video.timeline)),
            shell: shell,
            style: DaemonCaptureFrameInputs.style(options),
            audio: ExportAudio(video.sound, directory: folder),
            to: file
        )
        return DaemonCaptureExport(
            captureID: manifest.id,
            kind: .video,
            file: file,
            width: result.width,
            height: result.height,
            byteCount: result.byteCount,
            codec: .h264,
            durationNanoseconds: duration,
            frames: result.frames
        )
    }

    private static func exportFramedImage(
        _ manifest: DaemonCaptureManifest,
        folder: URL,
        options: DaemonCaptureExportOptions,
        to file: URL
    ) throws -> DaemonCaptureExport {
        let style = DaemonCaptureFrameInputs.style(options)
        if manifest.device.foldable {
            // A foldable is drawn in 3D, which only a Mac does: it leaves as the pose a Mac drew.
            return try exportDrawnPreview(manifest, folder: folder, style: style, to: file)
        }
        guard let shell = DaemonCaptureFrameInputs.shell(manifest, folder: folder) else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The device's frame is not available for this Capture.",
                details: [.init(key: "reason", value: "frame_missing")]
            )
        }
        guard let image = manifest.image else {
            throw TrailError(code: .internal, message: "The image's screen could not be read.")
        }
        let screen: Data
        do {
            screen = try Data(contentsOf: folder.appendingPathComponent(image.file))
        } catch {
            logger.debug("Image screen unreadable", ["capture": .id(manifest.id), "error.type": .type(of: error)])
            throw TrailError(code: .internal, message: "The image's screen could not be read.")
        }
        let drawn = try drawing {
            try CaptureFrameCairo.framedImage(
                screenPNG: screen,
                contentRotation: manifest.screen?.display?.contentRotation ?? 0,
                holding: manifest.screen?.devicePhysicalOrientation?.rawValue,
                shell: shell,
                style: style
            )
        }
        return try written(drawn, manifest: manifest, to: file)
    }

    /// The preview a Mac with the 3D model drew (`fold3D`), placed in the export's style.
    private static func exportDrawnPreview(
        _ manifest: DaemonCaptureManifest,
        folder: URL,
        style: CaptureStyle,
        to file: URL
    ) throws -> DaemonCaptureExport {
        let unavailable = TrailError(
            code: .capabilityUnavailable,
            message: "A foldable's framed image is drawn in 3D on a Mac; export it without a frame (framed false).",
            details: [.init(key: "reason", value: "fold_model_missing")]
        )
        guard let preview = manifest.preview, preview.look == "fold3D" else { throw unavailable }
        let data: Data
        do {
            data = try Data(contentsOf: folder.appendingPathComponent(preview.file))
        } catch {
            logger.debug("Drawn preview unreadable", ["capture": .id(manifest.id), "error.type": .type(of: error)])
            throw unavailable
        }
        let drawn = try drawing { try CaptureFrameCairo.placed(devicePNG: data, style: style) }
        return try written(drawn, manifest: manifest, to: file)
    }

    /// Runs a cairo drawing, its failures as the daemon's errors.
    private static func drawing(
        _ body: () throws -> (png: Data, width: Int, height: Int)
    ) throws -> (png: Data, width: Int, height: Int) {
        do {
            return try body()
        } catch let CaptureFrameDrawingFailure.cairoUnavailable(reason) {
            logger.debug("Framed export without cairo", ["reason": .private(reason)])
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Drawing the device frame needs cairo (the libcairo2 package); export without a frame (framed false) for the screen alone.",
                details: [.init(key: "reason", value: "cairo_missing")]
            )
        } catch {
            logger.debug("Framed export not drawn", ["error": .error(error)])
            throw TrailError(code: .internal, message: "The framed picture could not be drawn.")
        }
    }

    private static func written(
        _ drawn: (png: Data, width: Int, height: Int),
        manifest: DaemonCaptureManifest,
        to file: URL
    ) throws -> DaemonCaptureExport {
        try drawn.png.write(to: file, options: .atomic)
        return DaemonCaptureExport(
            captureID: manifest.id,
            kind: .image,
            file: file,
            width: drawn.width,
            height: drawn.height,
            byteCount: UInt64(drawn.png.count),
            codec: nil,
            durationNanoseconds: nil,
            frames: nil
        )
    }
}
extension ExportAudio {
    /// The Capture's recorded sound, if it has one, for an export.
    init?(_ sound: ScreenVideoSound, directory: URL) {
        guard case let .recorded(track) = sound else { return nil }
        self.init(file: directory.appendingPathComponent(track.file), startNanoseconds: track.startNanoseconds)
    }
}
#endif
