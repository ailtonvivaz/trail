import Foundation
import TrailRuntime
import TrailTools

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

    static func unsupportedHost() -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "A video as the Android Camera source is available only when Trail runs on a Mac; use an image.",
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
