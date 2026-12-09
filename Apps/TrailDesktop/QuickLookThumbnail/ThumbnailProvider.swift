import Foundation
import QuickLookThumbnailing

/// Finder's thumbnail of a `.trailcapture`: the picture the daemon drew into the package
/// (`QuickLook/Thumbnail.png`, a video's with its play badge), else the full preview. Nothing is
/// drawn here: the package already carries it.
final class ThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(
        for request: QLFileThumbnailRequest,
        _ handler: @escaping (QLThumbnailReply?, Error?) -> Void
    ) {
        let quickLook = request.fileURL.appendingPathComponent("QuickLook", isDirectory: true)
        for name in ["Thumbnail.png", "Preview.png"] {
            let picture = quickLook.appendingPathComponent(name)
            if FileManager.default.isReadableFile(atPath: picture.path) {
                handler(QLThumbnailReply(imageFileURL: picture), nil)
                return
            }
        }
        handler(nil, CocoaError(.fileNoSuchFile))
    }
}
