#if canImport(ImageIO)
    import CoreGraphics
    import Foundation
    import ImageIO
    import UniformTypeIdentifiers

    /// `ScreenCapture.reduced` with ImageIO (Apple platforms): a thumbnail of the longest side, then
    /// the encoder of the format.
    enum ScreenImageReducer {
        static func reduce(_ png: Data, maxSide: Int, format: ScreenImageFormat, quality: Double) throws -> Data {
            guard
                let source = CGImageSourceCreateWithData(png as CFData, nil),
                let original = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else { throw unreadable() }
            var image = original
            if max(original.width, original.height) > maxSide {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxSide,
                ]
                guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                else { throw unreadable() }
                image = thumbnail
            }
            let output = NSMutableData()
            guard
                let destination = CGImageDestinationCreateWithData(
                    output, format.type.identifier as CFString, 1, nil
                )
            else { throw unreadable() }
            CGImageDestinationAddImage(
                destination,
                image,
                (format == .jpeg ? [kCGImageDestinationLossyCompressionQuality: quality] : [:]) as CFDictionary
            )
            guard CGImageDestinationFinalize(destination) else { throw unreadable() }
            return output as Data
        }
    }

    extension ScreenImageFormat {
        var type: UTType { self == .png ? .png : .jpeg }
    }
#endif
