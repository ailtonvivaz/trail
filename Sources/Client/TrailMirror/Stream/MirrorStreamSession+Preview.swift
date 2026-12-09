import CoreGraphics
import CoreVideo
import IOSurface
import VideoToolbox

/// The picture the mirror holds now, taken on the main actor without touching its pixels (ios-shot-speed S1). Turn it
/// into an image off the main actor with `image(maxPixels:)`: the first conversion of a decoded frame costs seconds
/// on the main thread (seen 3.7 s on the first screenshot of a session).
public struct MirrorPictureSource: @unchecked Sendable {
    // IOSurface is thread-safe to read; the decoder never writes a surface it handed out again while we hold it.
    let surface: IOSurface
    let visibleWidth: Int?
    let visibleHeight: Int?

    /// The picture scaled to `maxPixels` on its long side, cropped to what the screen shows (the decoder pads it right
    /// and bottom: 1216×2656 for 1206×2622 shown). Video (lossy): only an instant preview while the device's own
    /// screenshot is on its way.
    public func image(maxPixels: Int = 192) -> CGImage? {
        var unmanaged: Unmanaged<CVPixelBuffer>?
        guard CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, nil, &unmanaged) == kCVReturnSuccess,
              let buffer = unmanaged?.takeRetainedValue()
        else { return nil }
        var full: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &full) == noErr, var image = full else {
            return nil
        }
        if let width = visibleWidth, let height = visibleHeight, width > 0, height > 0,
           width <= image.width, height <= image.height,
           let cropped = image.cropping(to: CGRect(x: 0, y: 0, width: width, height: height)) {
            image = cropped
        }
        let scale = min(1, Double(maxPixels) / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return image }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }
}

extension MirrorStreamSession {
    /// The picture of the screen the mirror holds now: what the 2D layer shows, else the last picture decoded for
    /// the 3D mirror; `nil` before the first picture. Cheap: no pixel is read here (`MirrorPictureSource.image`).
    public func currentPicture() -> MirrorPictureSource? {
        if let picture = displayBridge.lastPicture {
            return MirrorPictureSource(
                surface: picture.image,
                visibleWidth: picture.geometry.width,
                visibleHeight: picture.geometry.height
            )
        }
        guard let buffer = lastDecodedFrame, let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else {
            return nil
        }
        let visible = decodedFrameGeometry ?? geometry
        return MirrorPictureSource(surface: surface, visibleWidth: visible?.width, visibleHeight: visible?.height)
    }
}
