#if !canImport(ImageIO) && canImport(JPEG) && canImport(PNG)
    import Foundation
    import JPEG
    import PNG

    /// `ScreenCapture.reduced` off Apple platforms, in pure Swift: swift-png decodes, an area-average
    /// scale shrinks (never enlarges), and swift-jpeg or swift-png encodes.
    enum ScreenImageReducer {
        private enum Failure: Error {
            case unreadable
        }

        static func reduce(_ png: Data, maxSide: Int, format: ScreenImageFormat, quality: Double) throws -> Data {
            do {
                return try encode(png, maxSide: maxSide, format: format, quality: quality)
            } catch Failure.unreadable {
                throw unreadable()
            } catch {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "The screenshot could not be encoded.",
                    details: [.init(key: "reason", value: String(describing: error))]
                )
            }
        }

        private static func encode(_ png: Data, maxSide: Int, format: ScreenImageFormat, quality: Double) throws -> Data {
            var source = ByteSource(Array(png))
            let image: PNG.Image
            do {
                image = try PNG.Image.decompress(stream: &source)
            } catch {
                throw Failure.unreadable
            }
            let width = image.size.x
            let height = image.size.y
            guard width > 0, height > 0 else { throw Failure.unreadable }
            var pixels = image.unpack(as: PNG.RGBA<UInt8>.self)
            guard pixels.count == width * height else { throw Failure.unreadable }

            var size = (x: width, y: height)
            let longest = max(width, height)
            if longest > maxSide {
                // ImageIO's thumbnail rule: the longest side becomes `maxSide`, the other keeps the ratio.
                let scale = Double(maxSide) / Double(longest)
                size = (
                    x: max(1, Int((Double(width) * scale).rounded())),
                    y: max(1, Int((Double(height) * scale).rounded()))
                )
                pixels = areaAverage(pixels, from: (width, height), to: size)
            }

            switch format {
            case .png:
                let output = PNG.Image(
                    packing: pixels, size: size, layout: PNG.Layout(format: .rgba8(palette: [], fill: nil)))
                var destination = ByteDestination()
                try output.compress(stream: &destination, level: 1)
                return Data(destination.bytes)
            case .jpeg:
                return try jpeg(pixels, size: size, quality: quality)
            }
        }

        // MARK: - Scale

        /// Box filter with fractional edge weights: each output pixel is the exact area average of the
        /// source pixels it covers, which keeps text legible when shrinking.
        private static func areaAverage(
            _ pixels: [PNG.RGBA<UInt8>], from source: (x: Int, y: Int), to target: (x: Int, y: Int)
        ) -> [PNG.RGBA<UInt8>] {
            let columns = weights(source: source.x, target: target.x)
            let rows = weights(source: source.y, target: target.y)
            var output = [PNG.RGBA<UInt8>]()
            output.reserveCapacity(target.x * target.y)
            for row in rows {
                for column in columns {
                    var r = 0.0, g = 0.0, b = 0.0, a = 0.0, total = 0.0
                    for (y, wy) in row {
                        let base = y * source.x
                        for (x, wx) in column {
                            let weight = wx * wy
                            let pixel = pixels[base + x]
                            r += Double(pixel.r) * weight
                            g += Double(pixel.g) * weight
                            b += Double(pixel.b) * weight
                            a += Double(pixel.a) * weight
                            total += weight
                        }
                    }
                    output.append(PNG.RGBA(channel(r / total), channel(g / total), channel(b / total), channel(a / total)))
                }
            }
            return output
        }

        /// For each target index, the source indices it covers and how much of each.
        private static func weights(source: Int, target: Int) -> [[(Int, Double)]] {
            let step = Double(source) / Double(target)
            return (0..<target).map { index in
                let start = Double(index) * step
                let end = min(Double(source), start + step)
                var covered: [(Int, Double)] = []
                var position = Int(start)
                while Double(position) < end, position < source {
                    let overlap = min(end, Double(position + 1)) - max(start, Double(position))
                    if overlap > 0 { covered.append((position, overlap)) }
                    position += 1
                }
                return covered
            }
        }

        private static func channel(_ value: Double) -> UInt8 {
            UInt8(max(0, min(255, value.rounded())))
        }

        // MARK: - JPEG

        private static func jpeg(_ pixels: [PNG.RGBA<UInt8>], size: (x: Int, y: Int), quality: Double) throws -> Data {
            // Baseline YCbCr 4:2:0 with JFIF, the layout ImageIO writes.
            let layout = JPEG.Layout<JPEG.Common>(
                format: .ycc8,
                process: .baseline,
                components: [
                    1: (factor: (2, 2), qi: 0 as JPEG.Table.Quantization.Key),
                    2: (factor: (1, 1), qi: 1 as JPEG.Table.Quantization.Key),
                    3: (factor: (1, 1), qi: 1 as JPEG.Table.Quantization.Key),
                ],
                scans: [
                    .sequential((1, \.0, \.0)),
                    .sequential((2, \.1, \.1), (3, \.1, \.1)),
                ]
            )
            // The screen is opaque; a transparent pixel would be composited over black by any viewer.
            let rgb = pixels.map { JPEG.RGB($0.r, $0.g, $0.b) }
            let image = JPEG.Data.Rectangular<JPEG.Common>.pack(
                size: size,
                layout: layout,
                metadata: [.jfif(JPEG.JFIF(version: .v1_2, density: (1, 1, .inches)))],
                pixels: rgb
            )
            var destination = ByteDestination()
            try image.compress(
                stream: &destination,
                quanta: [
                    0: quanta(luminanceTable, quality: quality),
                    1: quanta(chrominanceTable, quality: quality),
                ]
            )
            return Data(destination.bytes)
        }

        /// The T.81 Annex K table scaled the way libjpeg maps a 0...1 quality (IJG `jpeg_quality_scaling`),
        /// in zigzag order.
        private static func quanta(_ table: [Int], quality: Double) -> [UInt16] {
            let percent = max(1, min(100, Int((quality * 100).rounded())))
            let scale = percent < 50 ? 5000 / percent : 200 - percent * 2
            var zigzag = [UInt16](repeating: 1, count: 64)
            for h in 0..<8 {
                for k in 0..<8 {
                    let value = (table[8 * h + k] * scale + 50) / 100
                    zigzag[JPEG.Table.Quantization.z(k: k, h: h)] = UInt16(max(1, min(255, value)))
                }
            }
            return zigzag
        }

        /// T.81 Annex K, Table K.1 (luminance), row major.
        private static let luminanceTable = [
            16, 11, 10, 16, 24, 40, 51, 61,
            12, 12, 14, 19, 26, 58, 60, 55,
            14, 13, 16, 24, 40, 57, 69, 56,
            14, 17, 22, 29, 51, 87, 80, 62,
            18, 22, 37, 56, 68, 109, 103, 77,
            24, 35, 55, 64, 81, 104, 113, 92,
            49, 64, 78, 87, 103, 121, 120, 101,
            72, 92, 95, 98, 112, 100, 103, 99,
        ]

        /// T.81 Annex K, Table K.2 (chrominance), row major.
        private static let chrominanceTable = [
            17, 18, 24, 47, 99, 99, 99, 99,
            18, 21, 26, 66, 99, 99, 99, 99,
            24, 26, 56, 99, 99, 99, 99, 99,
            47, 66, 99, 99, 99, 99, 99, 99,
            99, 99, 99, 99, 99, 99, 99, 99,
            99, 99, 99, 99, 99, 99, 99, 99,
            99, 99, 99, 99, 99, 99, 99, 99,
            99, 99, 99, 99, 99, 99, 99, 99,
        ]

        // MARK: - Streams

        private struct ByteSource: PNG.BytestreamSource {
            private let bytes: [UInt8]
            private var position = 0

            init(_ bytes: [UInt8]) { self.bytes = bytes }

            mutating func read(count: Int) -> [UInt8]? {
                guard count >= 0, count <= bytes.count - position else { return nil }
                defer { position += count }
                return Array(bytes[position..<(position + count)])
            }
        }

        private struct ByteDestination: PNG.BytestreamDestination, JPEG.Bytestream.Destination {
            var bytes: [UInt8] = []

            mutating func write(_ buffer: [UInt8]) -> Void? {
                bytes.append(contentsOf: buffer)
                return ()
            }
        }
    }
#endif
