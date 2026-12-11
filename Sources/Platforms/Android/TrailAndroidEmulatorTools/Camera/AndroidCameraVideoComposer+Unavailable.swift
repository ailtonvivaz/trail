#if !canImport(AVFoundation)
    import Foundation
    import TrailTools

    // Video sources stay on the Mac (AVFoundation); an image source works on every host.
    struct AndroidCameraVideoComposer: AndroidCameraVideoPreparing {
        func compose(source: URL, to destination: URL, canvas: AndroidCameraCanvas, fit: CameraSourceFit) async throws {
            throw AndroidCameraVideoError.unsupportedHost()
        }

        func posterPNG(of video: URL, canvas: AndroidCameraCanvas) async throws -> Data {
            throw AndroidCameraVideoError.unsupportedHost()
        }
    }
#endif
