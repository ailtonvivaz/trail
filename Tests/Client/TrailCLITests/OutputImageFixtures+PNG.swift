// PNG fixtures where CoreGraphics is missing (Linux).
#if !canImport(ImageIO)
    import Foundation
    import PNG

    func flatPNG(width: Int, height: Int) throws -> Data {
        let pixel = PNG.RGBA<UInt8>(51, 102, 204, 255)
        let image = PNG.Image(
            packing: [PNG.RGBA<UInt8>](repeating: pixel, count: width * height),
            size: (x: width, y: height),
            layout: PNG.Layout(format: .rgba8(palette: [], fill: nil))
        )
        var destination = PNGBytes()
        try image.compress(stream: &destination, level: 1)
        return Data(destination.bytes)
    }

    func pngSize(_ data: Data) throws -> (width: Int, height: Int) {
        var source = PNGBytes(bytes: Array(data))
        let image = try PNG.Image.decompress(stream: &source)
        return (image.size.x, image.size.y)
    }

    private struct PNGBytes: PNG.BytestreamSource, PNG.BytestreamDestination {
        var bytes: [UInt8] = []
        private var position = 0

        init(bytes: [UInt8] = []) { self.bytes = bytes }

        mutating func read(count: Int) -> [UInt8]? {
            guard count >= 0, count <= bytes.count - position else { return nil }
            defer { position += count }
            return Array(bytes[position..<(position + count)])
        }

        mutating func write(_ buffer: [UInt8]) -> Void? {
            bytes.append(contentsOf: buffer)
            return ()
        }
    }
#endif
