import Foundation
import PNG
import TrailAndroidShared
import TrailRuntime

/// Produces the bounded visual-observation sample used when the scrcpy video channel does not
/// expose decoded pixels. Capture remains on the existing ADB screenshot seam; no platform image
/// framework is required, so this path is portable to every Swift host supported by Android.
actor AndroidScreenshotVisualSampler {
    private enum Limits {
        // `unpack(as:)` materializes four UInt8 components per pixel. Keep that allocation bounded
        // independently from the already-bounded compressed PNG payload.
        static let maximumDecodedPixelCount = ScreenOutputLimits.maximumScreenshotBytes / 4
    }

    private struct PNGDataSource: PNG.BytestreamSource {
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

    private let capturer: AndroidScreenshotCapturer
    private var captureInFlight = false

    init(capturer: AndroidScreenshotCapturer = AndroidScreenshotCapturer()) {
        self.capturer = capturer
    }

    /// Captures and samples exactly one frame. A second overlapping request is rejected instead of
    /// queueing stale screenshots; the source is responsible for coalescing visual requests.
    func sample(
        adbPath: String,
        serial: String,
        geometry: ScreenGeometry,
        capturedAtMonotonicNanoseconds: UInt64,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidScreenStreamVisualFrame {
        guard !captureInFlight else {
            throw TrailError(
                code: .claimConflict,
                message: "An Android screenshot visual sample is already in flight."
            )
        }
        captureInFlight = true
        defer { captureInFlight = false }

        try Task.checkCancellation()
        let screenshot = try await capturer.capture(
            adbPath: adbPath,
            serial: serial,
            runnerGeometry: geometry,
            timeoutNanoseconds: timeoutNanoseconds
        )
        try Task.checkCancellation()

        let luma = try Self.decodeLuma(screenshot.png, expectedGeometry: screenshot.geometry)
        try Task.checkCancellation()
        return AndroidScreenStreamVisualFrame(
            capturedAtMonotonicNanoseconds: capturedAtMonotonicNanoseconds,
            geometry: screenshot.geometry,
            luma: luma
        )
    }

    private static func decodeLuma(
        _ png: Data,
        expectedGeometry: ScreenGeometry
    ) throws -> Data {
        let image: PNG.Image
        do {
            var source = PNGDataSource(png)
            image = try .decompress(stream: &source)
        } catch {
            throw invalidPNG(reason: "png_decode_failed")
        }

        guard let expectedPixelSize = expectedGeometry.pixelSize,
              image.size.x == expectedPixelSize.width,
              image.size.y == expectedPixelSize.height,
              image.size.x > 0,
              image.size.y > 0,
              image.size.x <= Limits.maximumDecodedPixelCount / image.size.y
        else {
            throw invalidPNG(reason: "png_decoded_geometry_invalid")
        }

        let pixels: [PNG.RGBA<UInt8>] = image.unpack(as: PNG.RGBA<UInt8>.self)
        guard pixels.count == image.size.x * image.size.y else {
            throw invalidPNG(reason: "png_decoded_storage_invalid")
        }

        let sampleWidth = VisualObservationLimits.sampleWidth
        let sampleHeight = VisualObservationLimits.sampleHeight
        var output = [UInt8](repeating: 0, count: VisualObservationLimits.sampleByteCount)
        for sampleY in 0 ..< sampleHeight {
            let sourceY = min(
                image.size.y - 1,
                ((sampleY * 2 + 1) * image.size.y) / (sampleHeight * 2)
            )
            for sampleX in 0 ..< sampleWidth {
                let sourceX = min(
                    image.size.x - 1,
                    ((sampleX * 2 + 1) * image.size.x) / (sampleWidth * 2)
                )
                let pixel = pixels[sourceY * image.size.x + sourceX]
                let red = UInt16(pixel.r)
                let green = UInt16(pixel.g)
                let blue = UInt16(pixel.b)
                output[sampleY * sampleWidth + sampleX] = UInt8(
                    (54 * red + 183 * green + 19 * blue) >> 8
                )
            }
        }
        return Data(output)
    }

    private static func invalidPNG(reason: String) -> TrailError {
        TrailError(
            code: .protocolMismatch,
            message: "The Android screenshot could not produce a bounded visual sample.",
            retryable: true,
            details: [
                .init(key: "operation", value: "android-visual-sample"),
                .init(key: "reason", value: reason),
            ]
        )
    }
}
