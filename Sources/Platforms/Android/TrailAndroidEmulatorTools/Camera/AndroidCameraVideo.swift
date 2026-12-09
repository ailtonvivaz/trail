import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import TrailRuntime
import TrailTools
import UniformTypeIdentifiers

/// Prepares a video for the Emulator's `videofile:` scene the way `AndroidCameraPNG.compose`
/// prepares an image: the Emulator draws any source into its camera frame with a center crop
/// (`ImageScaler::AspectFitZoom` in the Emulator's virtual scene renderer) and the app shows only
/// the canvas `safeArea`, so the fit has to be baked into the file Trail hands over.
protocol AndroidCameraVideoPreparing: Sendable {
    /// Writes `source` fitted into `canvas` at `destination` (H.264 MP4, no audio).
    func compose(
        source: URL,
        to destination: URL,
        canvas: AndroidCameraCanvas,
        fit: CameraSourceFit,
    ) async throws

    /// The video's first frame as the Emulator frame shows it: a `canvas`-sized PNG,
    /// the picture center-cropped to fill it like the Emulator does.
    func posterPNG(of video: URL, canvas: AndroidCameraCanvas) async throws -> Data
}

struct AndroidCameraVideoComposer: AndroidCameraVideoPreparing {
    func compose(
        source: URL,
        to destination: URL,
        canvas: AndroidCameraCanvas,
        fit: CameraSourceFit,
    ) async throws {
        let asset = AVURLAsset(url: source)
        let track: AVAssetTrack
        let duration: CMTime
        do {
            guard let first = try await asset.loadTracks(withMediaType: .video).first else {
                throw AndroidCameraVideoError.invalidSource(path: source.path, reason: "source_has_no_video")
            }
            track = first
            duration = try await asset.load(.duration)
        } catch let error as TrailError {
            throw error
        } catch {
            throw AndroidCameraVideoError.invalidSource(path: source.path, reason: "source_is_not_video")
        }
        let (naturalSize, preferredTransform, frameDuration) = try await track.load(
            .naturalSize,
            .preferredTransform,
            .minFrameDuration,
        )
        guard naturalSize.width > 0, naturalSize.height > 0, duration.seconds > 0 else {
            throw AndroidCameraVideoError.invalidSource(path: source.path, reason: "source_has_no_video")
        }

        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid,
        ) else {
            throw AndroidCameraVideoError.exportFailed(reason: "composition_track")
        }
        let range = CMTimeRange(start: .zero, duration: duration)
        do {
            try compositionTrack.insertTimeRange(range, of: track, at: .zero)
        } catch {
            throw AndroidCameraVideoError.invalidSource(path: source.path, reason: "source_is_not_video")
        }

        let placement = AndroidCameraVideoPlacement(
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            canvas: canvas,
            fit: fit,
        )
        var layer = AVVideoCompositionLayerInstruction.Configuration(assetTrack: compositionTrack)
        layer.setTransform(placement.transform, at: .zero)
        layer.setCropRectangle(placement.sourceCrop, at: .zero)
        // The composition takes only an RGB background (a gray color is ignored, leaving black).
        let level = CGFloat(canvas.background.component) / 255
        let instruction = AVVideoCompositionInstruction(configuration: .init(
            backgroundColor: CGColor(srgbRed: level, green: level, blue: level, alpha: 1),
            layerInstructions: [AVVideoCompositionLayerInstruction(configuration: layer)],
            timeRange: range,
        ))
        let videoComposition = AVVideoComposition(configuration: .init(
            frameDuration: frameDuration.isValid && frameDuration.seconds > 0
                ? frameDuration
                : CMTime(value: 1, timescale: 30),
            instructions: [instruction],
            renderSize: CGSize(width: canvas.width, height: canvas.height),
        ))

        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw AndroidCameraVideoError.exportFailed(reason: "export_session")
        }
        export.videoComposition = videoComposition
        export.shouldOptimizeForNetworkUse = false
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        do {
            try await export.export(to: destination, as: .mp4)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AndroidCameraVideoError.exportFailed(reason: String(describing: error))
        }
    }

    func posterPNG(of video: URL, canvas: AndroidCameraCanvas) async throws -> Data {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let image: CGImage
        do {
            image = try await generator.image(at: .zero).image
        } catch {
            throw AndroidCameraVideoError.invalidSource(path: video.path, reason: "source_is_not_video")
        }
        guard let context = CGContext(
            data: nil,
            width: canvas.width,
            height: canvas.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ) else {
            throw AndroidCameraVideoError.exportFailed(reason: "poster_context")
        }
        // The Emulator's frame: the picture scaled to fill it, centered, the excess cropped.
        let scale = max(
            CGFloat(canvas.width) / CGFloat(image.width),
            CGFloat(canvas.height) / CGFloat(image.height),
        )
        let drawn = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(
            x: (CGFloat(canvas.width) - drawn.width) / 2,
            y: (CGFloat(canvas.height) - drawn.height) / 2,
            width: drawn.width,
            height: drawn.height,
        ))
        guard let poster = context.makeImage() else {
            throw AndroidCameraVideoError.exportFailed(reason: "poster_image")
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw AndroidCameraVideoError.exportFailed(reason: "poster_encoder")
        }
        CGImageDestinationAddImage(destination, poster, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw AndroidCameraVideoError.exportFailed(reason: "poster_encoder")
        }
        return data as Data
    }
}

/// Where a video lands in the canvas: oriented upright, scaled by `fit` against the safe area
/// (the part the app shows) and centered in it, the same rule as `AndroidCameraPNG.compose`.
/// Anything outside the safe area is cropped away, so the rest of the canvas stays background.
struct AndroidCameraVideoPlacement: Equatable {
    /// Natural track coordinates to canvas coordinates (top-left origin).
    let transform: CGAffineTransform
    /// The part of the natural frame that reaches the safe area.
    let sourceCrop: CGRect
    /// Where the picture lands in the canvas, before the crop.
    let drawnRect: CGRect

    init(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        canvas: AndroidCameraCanvas,
        fit: CameraSourceFit,
    ) {
        let natural = CGRect(origin: .zero, size: naturalSize)
        let oriented = natural.applying(preferredTransform)
        let upright = preferredTransform.concatenating(
            CGAffineTransform(translationX: -oriented.minX, y: -oriented.minY)
        )
        let safe = CGRect(
            x: canvas.safeArea.x,
            y: canvas.safeArea.y,
            width: canvas.safeArea.width,
            height: canvas.safeArea.height,
        )
        let horizontal = safe.width / oriented.width
        let vertical = safe.height / oriented.height
        let scale = switch fit {
        case .contain: min(horizontal, vertical)
        case .cover: max(horizontal, vertical)
        }
        let drawn = CGSize(width: oriented.width * scale, height: oriented.height * scale)
        let origin = CGPoint(x: safe.midX - drawn.width / 2, y: safe.midY - drawn.height / 2)
        transform = upright
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: origin.x, y: origin.y))
        drawnRect = CGRect(origin: origin, size: drawn)
        let visible = drawnRect.intersection(safe)
        sourceCrop = visible.applying(transform.inverted()).intersection(natural).integral
            .intersection(natural)
    }
}

enum AndroidCameraVideoError {
    static func invalidSource(path: String, reason: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "The Android Camera video source is not a video the Mac can read.",
            details: [
                .init(key: "path", value: path),
                .init(key: "reason", value: reason),
            ],
        )
    }

    static func exportFailed(reason: String) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "The Android Camera video could not be prepared for the Emulator.",
            retryable: true,
            details: [.init(key: "reason", value: reason)],
        )
    }
}
