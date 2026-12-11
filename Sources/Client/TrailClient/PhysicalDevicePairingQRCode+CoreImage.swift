#if canImport(CoreImage)
    import CoreGraphics
    import CoreImage
    import CoreImage.CIFilterBuiltins
    import Foundation
    import ImageIO
    import UniformTypeIdentifiers

    extension PhysicalDevicePairingQRCode {
        public init(payload: String) throws {
            guard !payload.isEmpty else { throw Failure.emptyPayload }
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(payload.utf8)
            // Medium correction: a phone camera reads it at arm's length and the code stays small.
            filter.correctionLevel = "M"
            guard let image = filter.outputImage else { throw Failure.generationFailed }
            let extent = image.extent.integral
            let side = Int(extent.width)
            guard side > 0, Int(extent.height) == side,
                let cgImage = CIContext().createCGImage(image, from: extent)
            else { throw Failure.generationFailed }

            var pixels = [UInt8](repeating: 255, count: side * side)
            let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard
                    let context = CGContext(
                        data: buffer.baseAddress,
                        width: side,
                        height: side,
                        bitsPerComponent: 8,
                        bytesPerRow: side,
                        space: CGColorSpaceCreateDeviceGray(),
                        bitmapInfo: CGImageAlphaInfo.none.rawValue
                    )
                else { return false }
                context.interpolationQuality = .none
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
                return true
            }
            guard drawn else { throw Failure.generationFailed }
            let drawnModules = (0..<side).map { row in
                (0..<side).map { column in pixels[row * side + column] < 128 }
            }
            // CoreImage draws its own light border; the matrix keeps only the symbol (its outer
            // ring is the finder patterns, so the first dark row and column mark where it starts).
            guard let top = drawnModules.firstIndex(where: { $0.contains(true) }),
                  let bottom = drawnModules.lastIndex(where: { $0.contains(true) }),
                  let left = (0..<side).first(where: { column in drawnModules.contains { $0[column] } }),
                  let right = (0..<side).last(where: { column in drawnModules.contains { $0[column] } })
            else { throw Failure.generationFailed }
            self.init(modules: drawnModules[top...bottom].map { Array($0[left...right]) })
        }

        /// The code as a black-on-white PNG, `scale` pixels per module, with a four-module quiet zone.
        public func pngData(scale: Int = 8) throws -> Data {
            let margin = 4
            let scale = max(1, scale)
            let side = (modules.count + margin * 2) * scale
            var pixels = [UInt8](repeating: 255, count: side * side)
            for (row, line) in modules.enumerated() {
                for (column, isDark) in line.enumerated() where isDark {
                    let top = (row + margin) * scale
                    let left = (column + margin) * scale
                    for y in top..<(top + scale) {
                        for x in left..<(left + scale) {
                            pixels[y * side + x] = 0
                        }
                    }
                }
            }
            let image: CGImage? = pixels.withUnsafeMutableBytes { buffer in
                CGContext(
                    data: buffer.baseAddress,
                    width: side,
                    height: side,
                    bitsPerComponent: 8,
                    bytesPerRow: side,
                    space: CGColorSpaceCreateDeviceGray(),
                    bitmapInfo: CGImageAlphaInfo.none.rawValue
                )?.makeImage()
            }
            let output = NSMutableData()
            guard let image,
                let destination = CGImageDestinationCreateWithData(
                    output,
                    UTType.png.identifier as CFString,
                    1,
                    nil
                )
            else { throw Failure.generationFailed }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw Failure.generationFailed }
            return output as Data
        }
    }
#endif
