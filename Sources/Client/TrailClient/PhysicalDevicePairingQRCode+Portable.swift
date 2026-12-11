#if !canImport(CoreImage) && canImport(QRCodeGenerator) && canImport(PNG)
    import Foundation
    import PNG
    import QRCodeGenerator

    // Off the Mac (no CoreImage): Nayuki's encoder (swift-qrcode-generator, MIT) for the modules
    // and swift-png for the image, with the same correction level and quiet zone as `+CoreImage`.
    extension PhysicalDevicePairingQRCode {
        public init(payload: String) throws {
            guard !payload.isEmpty else { throw Failure.emptyPayload }
            let code: QRCode
            do {
                // The payload's UTF-8 bytes at medium correction, as CoreImage encodes it on the Mac:
                // a phone camera reads it at arm's length and the code stays small.
                code = try QRCode.encode(binary: Array(payload.utf8), ecl: .medium)
            } catch {
                // The encoder's error says only that the payload is too long; the payload is a secret.
                throw Failure.generationFailed
            }
            self.init(
                modules: (0..<code.size).map { row in
                    (0..<code.size).map { column in code.getModule(x: column, y: row) }
                }
            )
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
            let image = PNG.Image(
                packing: pixels,
                size: (x: side, y: side),
                layout: PNG.Layout(format: .v8(fill: nil, key: nil))
            )
            var destination = PNGBytes()
            do {
                try image.compress(stream: &destination)
            } catch {
                throw Failure.generationFailed
            }
            return Data(destination.bytes)
        }
    }

    private struct PNGBytes: PNG.BytestreamDestination {
        var bytes: [UInt8] = []

        mutating func write(_ buffer: [UInt8]) -> Void? {
            bytes.append(contentsOf: buffer)
            return ()
        }
    }
#endif
