import CoreGraphics
import CoreImage
import Darwin
import Foundation
import ImageIO
import TrailTools

enum CameraFrameInspectorError: Error, Equatable, Sendable {
    case invalidFrame
    case imageCreationFailed
    case encodingFailed(CameraPreviewFormat)
}

enum CameraFrameInspector {
    static func preview(
        frame: CameraFrameArena.Frame,
        geometry: CameraPixelGeometry,
        request: CameraPreviewRequest
    ) async throws -> CameraPreviewFrame {
        try Task.checkCancellation()
        let sourceWidth = frame.header.width
        let sourceHeight = frame.header.height
        guard geometry.width == sourceWidth, geometry.height == sourceHeight else {
            throw CameraFrameInspectorError.invalidFrame
        }

        let width = min(request.maxWidth ?? sourceWidth, sourceWidth)
        let height = max(1, Int((Double(sourceHeight) * Double(width) / Double(sourceWidth)).rounded()))
        let pixels = try await scaledBGRA(
            frame.bgra,
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            sourceBytesPerRow: frame.header.bytesPerRow,
            width: width,
            height: height
        )
        try Task.checkCancellation()
        guard let image = makeImage(bgra: pixels, width: width, height: height, bytesPerRow: width * 4)
        else { throw CameraFrameInspectorError.imageCreationFailed }

        let data = NSMutableData()
        let type = request.format == .png ? "public.png" : "public.jpeg"
        guard let destination = CGImageDestinationCreateWithData(
            data,
            type as CFString,
            1,
            nil
        ) else { throw CameraFrameInspectorError.encodingFailed(request.format) }
        let properties: CFDictionary = request.format == .jpeg
            ? [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary
            : [:] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else {
            throw CameraFrameInspectorError.encodingFailed(request.format)
        }
        try Task.checkCancellation()

        let scaleX = Double(width) / Double(sourceWidth)
        let scaleY = Double(height) / Double(sourceHeight)
        let safe = geometry.safeArea
        return CameraPreviewFrame(
            format: request.format,
            data: data as Data,
            width: width,
            height: height,
            origin: .injectedSource,
            safeArea: CameraFrameRect(
                x: Int((Double(safe.x) * scaleX).rounded()),
                y: Int((Double(safe.y) * scaleY).rounded()),
                width: Int((Double(safe.width) * scaleX).rounded()),
                height: Int((Double(safe.height) * scaleY).rounded())
            )
        )
    }

    static func codes(
        frame: CameraFrameArena.Frame,
        geometry: CameraPixelGeometry
    ) async throws -> [CameraFrameCode] {
        try Task.checkCancellation()
        guard geometry.width == frame.header.width,
              geometry.height == frame.header.height,
              let image = makeImage(
                  bgra: frame.bgra,
                  width: frame.header.width,
                  height: frame.header.height,
                  bytesPerRow: frame.header.bytesPerRow
              )
        else { throw CameraFrameInspectorError.invalidFrame }

        guard let detector = CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        ) else { return [] }
        let features = detector.features(in: CIImage(cgImage: image))
        try Task.checkCancellation()

        var codes: [CameraFrameCode] = []
        codes.reserveCapacity(min(features.count, CameraToolLimits.maximumDetectedCodes))
        for feature in features.prefix(CameraToolLimits.maximumDetectedCodes) {
            try Task.checkCancellation()
            guard let payload = (feature as? CIQRCodeFeature)?.messageString,
                  !payload.isEmpty,
                  payload.lengthOfBytes(using: .utf8) <= CameraToolLimits.maximumCodePayloadBytes
            else { continue }
            codes.append(try CameraFrameCode(payload: payload))
        }
        return codes
    }

    private static func scaledBGRA(
        _ source: Data,
        sourceWidth: Int,
        sourceHeight: Int,
        sourceBytesPerRow: Int,
        width: Int,
        height: Int
    ) async throws -> Data {
        guard sourceWidth > 0, sourceHeight > 0,
              sourceBytesPerRow >= sourceWidth * 4,
              source.count >= sourceBytesPerRow * sourceHeight
        else { throw CameraFrameInspectorError.invalidFrame }
        if width == sourceWidth, height == sourceHeight, sourceBytesPerRow == width * 4 {
            return source
        }

        var output = Data(count: width * height * 4)
        for y in 0 ..< height {
            if y.isMultiple(of: 32) { try Task.checkCancellation() }
            let sourceY = min(sourceHeight - 1, y * sourceHeight / height)
            output.withUnsafeMutableBytes { destination in
                source.withUnsafeBytes { input in
                    guard let destinationBase = destination.baseAddress,
                          let inputBase = input.baseAddress
                    else { return }
                    for x in 0 ..< width {
                        let sourceX = min(sourceWidth - 1, x * sourceWidth / width)
                        memcpy(
                            destinationBase.advanced(by: (y * width + x) * 4),
                            inputBase.advanced(by: sourceY * sourceBytesPerRow + sourceX * 4),
                            4
                        )
                    }
                }
            }
        }
        return output
    }

    private static func makeImage(
        bgra: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> CGImage? {
        guard width > 0, height > 0,
              bytesPerRow >= width * 4,
              bgra.count >= bytesPerRow * height,
              let provider = CGDataProvider(data: bgra as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.union(
                CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
            ),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
