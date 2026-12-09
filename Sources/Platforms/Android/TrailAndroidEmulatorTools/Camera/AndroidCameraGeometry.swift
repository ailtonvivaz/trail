import Foundation
import PNG
import TrailRuntime
import TrailTools

struct AndroidCameraCanvas: Sendable, Hashable {
    static let emulatorDefault = Self(width: 640, height: 480, background: .white)
    static let visibleWidthRatio = 0.5625

    enum Background: Sendable, Hashable {
        case black
        case white

        var component: UInt8 {
            switch self {
            case .black: 0
            case .white: 255
            }
        }
    }

    let width: Int
    let height: Int
    let background: Background

    var safeArea: CameraFrameRect {
        CameraFrameRect(
            x: 0,
            y: 0,
            width: Int((Double(width) * Self.visibleWidthRatio).rounded(.down)),
            height: height,
        )
    }
}

/// Where a source lands in the camera canvas: scaled by `fit` against the safe area, centered in it,
/// and which source pixel the top-left of the drawn area samples. Pure rect math behind
/// `AndroidCameraPNG.compose`.
struct AndroidCameraComposeLayout: Sendable, Equatable {
    let scale: Double
    let drawWidth: Int
    let drawHeight: Int
    let offsetX: Int
    let offsetY: Int
    let sampleX: Double
    let sampleY: Double
}

extension AndroidCameraComposeLayout {
    init(sourceWidth: Int, sourceHeight: Int, canvas: AndroidCameraCanvas, fit: CameraSourceFit) {
        let safeArea = canvas.safeArea
        let horizontalScale = Double(safeArea.width) / Double(sourceWidth)
        let verticalScale = Double(safeArea.height) / Double(sourceHeight)
        scale =
            switch fit {
            case .contain: min(horizontalScale, verticalScale)
            case .cover: max(horizontalScale, verticalScale)
            }
        drawWidth = min(
            safeArea.width,
            max(1, Int((Double(sourceWidth) * scale).rounded(.down))),
        )
        drawHeight = min(
            safeArea.height,
            max(1, Int((Double(sourceHeight) * scale).rounded(.down))),
        )
        offsetX = safeArea.x + (safeArea.width - drawWidth) / 2
        offsetY = safeArea.y + (safeArea.height - drawHeight) / 2
        sampleX = max(0, (Double(sourceWidth) - Double(drawWidth) / scale) / 2)
        sampleY = max(0, (Double(sourceHeight) - Double(drawHeight) / scale) / 2)
    }
}

/// The size a preview thumbnail takes: every `step`-th source pixel, rounded up. `nil` when the
/// source already fits `maxWidth` (the thumbnail is the source itself).
struct AndroidCameraThumbnailLayout: Sendable, Equatable {
    let step: Int
    let width: Int
    let height: Int
}

extension AndroidCameraThumbnailLayout {
    init?(sourceWidth: Int, sourceHeight: Int, maxWidth: Int) {
        guard maxWidth < sourceWidth else { return nil }
        step = Int(ceil(Double(sourceWidth) / Double(maxWidth)))
        width = Int(ceil(Double(sourceWidth) / Double(step)))
        height = Int(ceil(Double(sourceHeight) / Double(step)))
    }
}

enum AndroidCameraPNG {
    private static let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
    private static let maximumInputBytes = 64 * 1024 * 1024
    private static let maximumDecodedPixels = 32 * 1024 * 1024

    static func readSource(at url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true,
              let byteCount = values.fileSize,
              byteCount > 0,
              byteCount <= maximumInputBytes
        else {
            throw invalidSource(path: url.path, reason: "source_file_invalid")
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.starts(with: signature) else {
            throw invalidSource(path: url.path, reason: "source_is_not_png")
        }
        return data
    }

    static func dimensions(of data: Data) -> (width: Int, height: Int)? {
        guard data.count >= 33,
              data.starts(with: signature),
              data[8 ..< 12].elementsEqual([0, 0, 0, 13]),
              data[12 ..< 16].elementsEqual([73, 72, 68, 82])
        else { return nil }
        let width = data[16 ..< 20].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let height = data[20 ..< 24].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard width > 0,
              height > 0,
              Int(width) <= maximumDecodedPixels / Int(height)
        else { return nil }
        return (Int(width), Int(height))
    }

    /// Fully validates the PNG stream and its decoded pixel bounds.
    ///
    /// `dimensions(of:)` is intentionally a cheap, bounded IHDR inspection. Callers that return
    /// unmodified source bytes across a trust boundary must use this method first.
    static func validatedDimensions(of data: Data) throws -> (width: Int, height: Int) {
        let decoded = try decode(data)
        return (decoded.width, decoded.height)
    }

    static func compose(
        _ input: Data,
        canvas: AndroidCameraCanvas = .emulatorDefault,
        fit: CameraSourceFit = .contain,
    ) throws -> Data {
        try Task.checkCancellation()
        let source = try decode(input)
        let layout = AndroidCameraComposeLayout(
            sourceWidth: source.width,
            sourceHeight: source.height,
            canvas: canvas,
            fit: fit,
        )
        let scale = layout.scale
        let drawWidth = layout.drawWidth
        let drawHeight = layout.drawHeight
        let offsetX = layout.offsetX
        let offsetY = layout.offsetY
        let sampleX = layout.sampleX
        let sampleY = layout.sampleY

        let background = PNG.RGBA<UInt8>(
            canvas.background.component,
            canvas.background.component,
            canvas.background.component,
            .max,
        )
        var output = [PNG.RGBA<UInt8>](
            repeating: background,
            count: canvas.width * canvas.height
        )
        for y in 0 ..< drawHeight {
            if y.isMultiple(of: 32) {
                try Task.checkCancellation()
            }
            let sourceY = min(
                source.height - 1,
                Int((sampleY + Double(y) / scale).rounded(.down)),
            )
            for x in 0 ..< drawWidth {
                let sourceX = min(
                    source.width - 1,
                    Int((sampleX + Double(x) / scale).rounded(.down)),
                )
                let sourcePixel = source.pixels[sourceY * source.width + sourceX]
                output[(offsetY + y) * canvas.width + offsetX + x] = PNG.RGBA(
                    sourcePixel.r,
                    sourcePixel.g,
                    sourcePixel.b,
                    .max,
                )
            }
        }
        try Task.checkCancellation()
        return try encode(output, width: canvas.width, height: canvas.height)
    }

    static func solid(
        canvas: AndroidCameraCanvas = .emulatorDefault,
    ) throws -> Data {
        try Task.checkCancellation()
        let component = canvas.background.component
        let pixel = PNG.RGBA<UInt8>(component, component, component, .max)
        return try encode(
            [PNG.RGBA<UInt8>](repeating: pixel, count: canvas.width * canvas.height),
            width: canvas.width,
            height: canvas.height,
        )
    }

    static func thumbnail(_ input: Data, maxWidth: Int) throws -> Data {
        try Task.checkCancellation()
        let source = try decode(input)
        guard let layout = AndroidCameraThumbnailLayout(
            sourceWidth: source.width,
            sourceHeight: source.height,
            maxWidth: maxWidth,
        ) else { return input }
        let step = layout.step
        let width = layout.width
        let height = layout.height
        var output = [PNG.RGBA<UInt8>]()
        output.reserveCapacity(width * height)
        for y in 0 ..< height {
            if y.isMultiple(of: 32) {
                try Task.checkCancellation()
            }
            for x in 0 ..< width {
                let sourceX = min(source.width - 1, x * step)
                let sourceY = min(source.height - 1, y * step)
                let pixel = source.pixels[sourceY * source.width + sourceX]
                output.append(PNG.RGBA(pixel.r, pixel.g, pixel.b, .max))
            }
        }
        try Task.checkCancellation()
        return try encode(output, width: width, height: height)
    }

    static func decodePixels(_ data: Data) throws -> (
        width: Int,
        height: Int,
        pixels: [PNG.RGBA<UInt8>]
    ) {
        try decode(data)
    }

    static func pixel(
        in data: Data,
        x: Int,
        y: Int,
    ) throws -> (red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8) {
        let decoded = try decode(data)
        guard x >= 0, y >= 0, x < decoded.width, y < decoded.height else {
            throw TrailError(
                code: .invalidArgument,
                message: "The requested Android Camera pixel is outside the PNG bounds.",
            )
        }
        let pixel = decoded.pixels[y * decoded.width + x]
        return (pixel.r, pixel.g, pixel.b, pixel.a)
    }

    private static func decode(_ data: Data) throws -> (
        width: Int,
        height: Int,
        pixels: [PNG.RGBA<UInt8>]
    ) {
        try Task.checkCancellation()
        guard let header = dimensions(of: data),
              header.width <= maximumDecodedPixels / header.height
        else {
            throw invalidSource(path: nil, reason: "png_geometry_invalid")
        }
        let image: PNG.Image
        do {
            var stream = DataSource(data)
            image = try PNG.Image.decompress(stream: &stream)
        } catch {
            throw invalidSource(path: nil, reason: "png_decode_failed")
        }
        guard image.size.x > 0,
              image.size.y > 0,
              image.size.x <= maximumDecodedPixels / image.size.y
        else {
            throw invalidSource(path: nil, reason: "png_geometry_invalid")
        }
        try Task.checkCancellation()
        let pixels = image.unpack(as: PNG.RGBA<UInt8>.self)
        guard pixels.count == image.size.x * image.size.y else {
            throw invalidSource(path: nil, reason: "png_storage_invalid")
        }
        return (image.size.x, image.size.y, pixels)
    }

    private static func encode(
        _ pixels: [PNG.RGBA<UInt8>],
        width: Int,
        height: Int,
    ) throws -> Data {
        try Task.checkCancellation()
        let image = PNG.Image(
            packing: pixels,
            size: (x: width, y: height),
            layout: PNG.Layout(format: .rgba8(palette: [], fill: nil)),
        )
        var stream = DataDestination()
        // Camera source swaps are interactive and the fixed 640×480 file is local. Lossless level 1
        // avoids swift-png's expensive archival levels without changing a single source pixel.
        try image.compress(stream: &stream, level: 1)
        return Data(stream.bytes)
    }

    private static func invalidSource(path: String?, reason: String) -> TrailError {
        var details = [TrailErrorDetail(key: "reason", value: reason)]
        if let path {
            details.append(.init(key: "path", value: path))
        }
        return TrailError(
            code: .invalidArgument,
            message: "The Android Camera image source is not a supported PNG.",
            details: details,
        )
    }

    private struct DataSource: PNG.BytestreamSource {
        private let bytes: [UInt8]
        private var position = 0

        init(_ data: Data) {
            bytes = Array(data)
        }

        mutating func read(count: Int) -> [UInt8]? {
            guard count >= 0, count <= bytes.count - position else { return nil }
            defer { position += count }
            return Array(bytes[position ..< position + count])
        }
    }

    private struct DataDestination: PNG.BytestreamDestination {
        var bytes: [UInt8] = []

        mutating func write(_ buffer: [UInt8]) -> Void? {
            bytes.append(contentsOf: buffer)
            return ()
        }
    }
}
