import Foundation
import TrailRuntime

/// Exports an image Capture without frame where the frame renderer is absent (off the Mac): the
/// screen as the Capture keeps it, a PNG upright as the interface drew it, which is also what the
/// Mac's renderer writes for an unframed image.
enum DaemonImagePlainExporter {
    static func export(_ manifest: DaemonCaptureManifest, folder: URL, to file: URL) throws -> DaemonCaptureExport {
        guard let image = manifest.image else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Capture has no image to export.",
                details: [.init(key: "captureId", value: manifest.id)]
            )
        }
        let png = try Data(contentsOf: folder.appendingPathComponent(image.file))
        guard let size = pixelSize(png) else {
            throw TrailError(
                code: .internal,
                message: "The Capture's screen is not a readable PNG.",
                details: [.init(key: "captureId", value: manifest.id)]
            )
        }
        try png.write(to: file, options: .atomic)
        return DaemonCaptureExport(
            captureID: manifest.id,
            kind: .image,
            file: file,
            width: size.width,
            height: size.height,
            byteCount: UInt64(png.count),
            codec: nil,
            durationNanoseconds: nil,
            frames: nil
        )
    }

    /// Width and height from the PNG's IHDR chunk (bytes 16–23, big-endian).
    private static func pixelSize(_ png: Data) -> (width: Int, height: Int)? {
        let bytes = [UInt8](png.prefix(24))
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard bytes.count == 24, Array(bytes[0 ..< 8]) == signature, Array(bytes[12 ..< 16]) == Array("IHDR".utf8)
        else { return nil }
        let value = { (offset: Int) in bytes[offset ..< offset + 4].reduce(0) { $0 << 8 | Int($1) } }
        return (value(16), value(20))
    }
}
