import CoreGraphics
import Foundation
import ImageIO

public enum CameraFrameFit: String, Codable, Sendable {
    case contain
    case cover
}

public struct CameraPixelRect: Codable, Equatable, Sendable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct CameraPixelGeometry: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let safeArea: CameraPixelRect

    public init(width: Int, height: Int, safeArea: CameraPixelRect? = nil) throws {
        guard width > 0, height > 0 else {
            throw CameraFrameComposer.CompositionError.invalidGeometry
        }
        let resolved = safeArea ?? CameraPixelRect(x: 0, y: 0, width: width, height: height)
        guard resolved.width > 0, resolved.height > 0,
              resolved.x >= 0, resolved.y >= 0,
              resolved.x + resolved.width <= width,
              resolved.y + resolved.height <= height
        else { throw CameraFrameComposer.CompositionError.invalidSafeArea }
        self.width = width
        self.height = height
        self.safeArea = resolved
    }

    /// A 4:3 sensor with the same orientation as the simulated screen.
    public static func cameraSensor(
        screenWidth: Int,
        screenHeight: Int,
        longSide: Int
    ) throws -> CameraPixelGeometry {
        guard screenWidth > 0, screenHeight > 0, longSide > 0 else {
            throw CameraFrameComposer.CompositionError.invalidGeometry
        }
        let shortSide = Int((Double(longSide) * 0.75).rounded())
        let width = screenHeight >= screenWidth ? shortSide : longSide
        let height = screenHeight >= screenWidth ? longSide : shortSide

        let screenAspect = Double(screenWidth) / Double(screenHeight)
        let frameAspect = Double(width) / Double(height)
        let safeWidth: Int
        let safeHeight: Int
        if frameAspect > screenAspect {
            safeWidth = Int((Double(height) * screenAspect).rounded())
            safeHeight = height
        } else {
            safeWidth = width
            safeHeight = Int((Double(width) / screenAspect).rounded())
        }
        return try CameraPixelGeometry(
            width: width,
            height: height,
            safeArea: CameraPixelRect(
                x: (width - safeWidth) / 2,
                y: (height - safeHeight) / 2,
                width: safeWidth,
                height: safeHeight
            )
        )
    }
}

public struct ComposedCameraFrame: Sendable {
    public let width: Int
    public let height: Int
    public let bgra: Data
    public let content: CameraPixelRect

    public init(width: Int, height: Int, bgra: Data, content: CameraPixelRect) {
        self.width = width
        self.height = height
        self.bgra = bgra
        self.content = content
    }
}

public enum CameraFrameComposer {
    public enum CompositionError: Error, Equatable, Sendable {
        case invalidGeometry
        case invalidSafeArea
        case invalidImage(String)
        case allocationFailed
        case sizeOverflow
    }

    public static func loadImage(at fileURL: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(
                  source,
                  0,
                  [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              )
        else { throw CompositionError.invalidImage(fileURL.path) }
        return image
    }

    /// Composes an image into the canonical BGRA camera sensor.
    ///
    /// Scaling is calculated against the full sensor frame (`geometry.width × geometry.height`),
    /// matching real camera sensors: `contain` touches the sensor's full width or height without
    /// four-sided margins, and `cover` fills the whole sensor. Apps apply their own viewport crop
    /// (`videoGravity`) on top, just as on a physical device. Core Graphics performs high-quality
    /// resampling while writing directly into the final BGRA buffer.
    public static func compose(
        _ source: CGImage,
        geometry: CameraPixelGeometry,
        fit: CameraFrameFit,
        mirror: Bool = false
    ) throws -> ComposedCameraFrame {
        guard source.width > 0, source.height > 0 else {
            throw CompositionError.invalidImage("empty image")
        }
        let (pixelCount, pixelOverflow) = geometry.width.multipliedReportingOverflow(
            by: geometry.height
        )
        let (byteCount, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !pixelOverflow, !byteOverflow else { throw CompositionError.sizeOverflow }

        let scaleX = Double(geometry.width) / Double(source.width)
        let scaleY = Double(geometry.height) / Double(source.height)
        let scale = fit == .cover ? max(scaleX, scaleY) : min(scaleX, scaleY)
        // Do not clamp axes independently: cover commonly exceeds the frame on one axis. The
        // destination keeps the source aspect ratio and CGContext clips the overflow at the frame.
        let drawWidth = max(1, Int((Double(source.width) * scale).rounded()))
        let drawHeight = max(1, Int((Double(source.height) * scale).rounded()))
        let drawX = Int((Double(geometry.width - drawWidth) / 2).rounded())
        let drawY = Int((Double(geometry.height - drawHeight) / 2).rounded())
        let content = CameraPixelRect(
            x: drawX,
            y: drawY,
            width: drawWidth,
            height: drawHeight
        )

        var pixels = Data(count: byteCount)
        let created = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let baseAddress = raw.baseAddress,
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: baseAddress,
                      width: geometry.width,
                      height: geometry.height,
                      bitsPerComponent: 8,
                      bytesPerRow: geometry.width * 4,
                      space: colorSpace,
                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                          | CGImageAlphaInfo.noneSkipFirst.rawValue
                  )
            else { return false }

            // The alpha byte is ignored by the guest, but 0xff keeps the frame valid for consumers
            // that preserve it. BGRA black is therefore 00 00 00 ff.
            context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: geometry.width, height: geometry.height))
            context.interpolationQuality = .high

            // Row 0 of a CGBitmapContext's backing store is the TOP of the picture, which is what
            // every consumer expects (inspector CGImage, guest CVPixelBuffer). Do NOT flip the
            // context: its user space is bottom-left, so an upright draw already lands upright in
            // memory. Only the destination rect is converted from the top-left geometry
            // convention (`content`, safe area) to Core Graphics' bottom-left y.
            //
            // `mirror` flips the drawn content horizontally around the center of its own content
            // rect (a selfie camera), never the whole frame: the letterbox stays where it is.
            if mirror {
                let centerX = Double(drawX) + Double(drawWidth) / 2
                context.translateBy(x: centerX, y: 0)
                context.scaleBy(x: -1, y: 1)
                context.translateBy(x: -centerX, y: 0)
            }
            context.draw(
                source,
                in: CGRect(
                    x: drawX,
                    y: geometry.height - drawY - drawHeight,
                    width: drawWidth,
                    height: drawHeight
                )
            )
            return true
        }
        guard created else { throw CompositionError.allocationFailed }
        return ComposedCameraFrame(
            width: geometry.width,
            height: geometry.height,
            bgra: pixels,
            content: content
        )
    }
}
