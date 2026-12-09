import Crypto
import Foundation
import OpenAPIRuntime
import TrailAPITypes

enum ScreenshotWireMapper {
    static func capture(
        _ response: Operations.CaptureScreenImage.Output.Ok,
        protocolVersion: TrailProtocolVersion
    ) async throws -> ScreenCapture {
        let headers = response.headers
        let correlationID: String = try require(
            headers.xTrailCorrelationID,
            field: "X-Trail-Correlation-ID"
        )
        let deviceID: String = try require(
            headers.xTrailDeviceID,
            field: "X-Trail-Device-ID"
        )
        let sessionID: String = try require(
            headers.xTrailSessionID,
            field: "X-Trail-Session-ID"
        )
        let generationValue: Int = try require(
            headers.xTrailSessionGeneration,
            field: "X-Trail-Session-Generation"
        )
        let capturedAtValue: Int = try require(
            headers.xTrailCapturedAtNanoseconds,
            field: "X-Trail-Captured-At-Nanoseconds"
        )
        let viewportX: Double = try require(
            headers.xTrailViewportX,
            field: "X-Trail-Viewport-X"
        )
        let viewportY: Double = try require(
            headers.xTrailViewportY,
            field: "X-Trail-Viewport-Y"
        )
        let viewportWidth: Double = try require(
            headers.xTrailViewportWidth,
            field: "X-Trail-Viewport-Width"
        )
        let viewportHeight: Double = try require(
            headers.xTrailViewportHeight,
            field: "X-Trail-Viewport-Height"
        )
        let pixelWidth: Int = try require(
            headers.xTrailPixelWidth,
            field: "X-Trail-Pixel-Width"
        )
        let pixelHeight: Int = try require(
            headers.xTrailPixelHeight,
            field: "X-Trail-Pixel-Height"
        )
        let scale: Double = try require(
            headers.xTrailScreenScale,
            field: "X-Trail-Screen-Scale"
        )
        let orientation: Components.Schemas.ScreenOrientation = try require(
            headers.xTrailScreenOrientation,
            field: "X-Trail-Screen-Orientation"
        )
        let declaredSHA256: String = try require(
            headers.xTrailContentSHA256,
            field: "X-Trail-Content-SHA256"
        )

        guard !correlationID.isEmpty,
              !deviceID.isEmpty,
              !sessionID.isEmpty,
              let generation = UInt64(exactly: generationValue),
              generation > 0,
              let capturedAt = UInt64(exactly: capturedAtValue),
              digestIsCanonical(declaredSHA256)
        else {
            throw invalid("screenshot.provenance")
        }

        let geometry = try GeneratedModelMapper.screenGeometry(.init(
            viewportInScreenPoints: .init(
                x: viewportX,
                y: viewportY,
                width: viewportWidth,
                height: viewportHeight
            ),
            pixelSize: .init(width: pixelWidth, height: pixelHeight),
            scale: scale,
            orientation: orientation,
            devicePhysicalOrientation: headers.xTrailDevicePhysicalOrientation
        ))

        let png: Data
        do {
            png = try await Data(
                collecting: response.body.png,
                upTo: ScreenOutputLimits.maximumScreenshotBytes
            )
        } catch {
            throw invalid("screenshot.body")
        }
        guard !png.isEmpty else {
            throw invalid("screenshot.body")
        }

        let pngPixelSize = try pngPixelSize(png)
        guard pngPixelSize == geometry.pixelSize else {
            throw invalid("screenshot.png.IHDR")
        }

        let computedSHA256 = sha256(png)
        guard computedSHA256 == declaredSHA256 else {
            throw invalid("screenshot.sha256")
        }

        return ScreenCapture(
            deviceID: deviceID,
            png: png,
            geometry: geometry,
            sha256: computedSHA256,
            sessionID: sessionID,
            generation: generation,
            capturedAtMonotonicNanoseconds: capturedAt,
            metadata: ResponseMetadata(
                protocolVersion: protocolVersion,
                correlationID: correlationID
            )
        )
    }

    static func sha256(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var encoded: [UInt8] = []
        encoded.reserveCapacity(64)
        for byte in SHA256.hash(data: data) {
            encoded.append(digits[Int(byte >> 4)])
            encoded.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: encoded, as: UTF8.self)
    }

    private static func pngPixelSize(_ data: Data) throws -> ScreenPixelSize {
        let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        guard data.count >= 33,
              Array(data.prefix(8)) == signature,
              readUInt32(data[8 ..< 12]) == 13,
              String(decoding: data[12 ..< 16], as: UTF8.self) == "IHDR",
              let width = Int(exactly: readUInt32(data[16 ..< 20])),
              let height = Int(exactly: readUInt32(data[20 ..< 24])),
              width > 0,
              height > 0
        else {
            throw invalid("screenshot.png.IHDR")
        }
        return ScreenPixelSize(width: width, height: height)
    }

    private static func readUInt32(_ bytes: Data.SubSequence) -> UInt32 {
        bytes.reduce(into: UInt32(0)) { value, byte in
            value = (value << 8) | UInt32(byte)
        }
    }

    private static func digestIsCanonical(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    private static func require<Value>(_ value: Value?, field: String) throws -> Value {
        guard let value else { throw invalid(field) }
        return value
    }

    private static func invalid(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .protocolMismatch,
            message: "The daemon returned an invalid screenshot response.",
            details: [.init(key: "field", value: field)]
        )
    }
}
