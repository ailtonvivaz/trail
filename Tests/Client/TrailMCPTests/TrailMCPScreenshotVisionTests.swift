// Fixtures and checks use CoreGraphics/ImageIO; the Linux codec has PortableScreenImageCodecTests.
#if canImport(CoreGraphics)
import CoreGraphics
import Foundation
import ImageIO
import MCP
import Testing
import TrailClient
import UniformTypeIdentifiers

@testable import TrailMCP

@Suite("TrailMCP screenshot vision simulation")
struct TrailMCPScreenshotVisionTests {
    @Test("a vision screenshot returns the filtered image and names the vision")
    func filteredImage() async throws {
        let png = try redPNG()
        let tool = try screenshotTool(png: png)

        let plain = try await tool.handler(["resolution": "native"])
        let filtered = try await tool.handler(["vision": "protan", "level": 10, "resolution": "native"])

        #expect(imageData(plain) == png)
        #expect(imageData(filtered) != png)
        #expect(filtered.structuredContent?.objectValue?["vision"] == "protan")
        #expect(plain.structuredContent?.objectValue?["vision"] == nil)
        #expect(
            TrailMCPSchemaConformance.violations(
                of: try #require(filtered.structuredContent),
                against: try #require(tool.tool.outputSchema)
            ) == []
        )
    }

    @Test("the default image is a JPEG of at most 1024 px and 200 kB; native is the original PNG")
    func defaultIsReduced() async throws {
        let png = try syntheticScreenPNG(width: 1206, height: 2622)
        let tool = try screenshotTool(png: png)

        let reduced = try await tool.handler([:])
        let native = try await tool.handler(["resolution": "native"])

        let jpeg = try #require(imageData(reduced))
        #expect(imageMime(reduced) == "image/jpeg")
        #expect(jpeg.count <= 200_000)
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(max(decoded.width, decoded.height) == 1024)
        #expect(decoded.height == 1024 && decoded.width == 471)
        #expect(imageData(native) == png)
        #expect(imageMime(native) == "image/png")
        print("SYNTHETIC png=\(png.count) jpeg=\(jpeg.count)")
    }

    @Test("vision is applied to the full frame before it is reduced")
    func visionBeforeReduction() async throws {
        let png = try syntheticScreenPNG(width: 1206, height: 2622)
        let tool = try screenshotTool(png: png)

        let plain = try #require(imageData(try await tool.handler([:])))
        let grayscale = try #require(imageData(try await tool.handler(["vision": "grayscale"])))
        #expect(plain != grayscale)
        #expect(imageMime(try await tool.handler(["vision": "grayscale"])) == "image/jpeg")
        let source = try #require(CGImageSourceCreateWithData(grayscale as CFData, nil))
        #expect(CGImageSourceCreateImageAtIndex(source, 0, nil)?.height == 1024)
    }

    @Test("an unknown resolution is rejected")
    func rejectsResolution() async throws {
        let tool = try screenshotTool(png: try redPNG())
        await #expect(throws: (any Error).self) {
            _ = try await tool.handler(["resolution": "huge"])
        }
    }

    @Test("level without vision and out-of-range levels fail before capture")
    func rejectsLevels() async throws {
        let tool = try screenshotTool(png: try redPNG())

        for arguments: [String: Value] in [["level": 3], ["vision": "deutan", "level": 11]] {
            await #expect(throws: TrailMCPArgumentError.self) {
                _ = try await tool.handler(arguments)
            }
        }
    }
}

private func screenshotTool(png: Data) throws -> TrailMCPToolDefinition {
    let capture = ScreenCapture(
        deviceID: "device-a",
        png: png,
        geometry: ScreenGeometry(
            viewportInScreenPoints: .init(x: 0, y: 0, width: 4, height: 4),
            pixelSize: .init(width: 4, height: 4),
            scale: 1,
            orientation: .portrait,
            devicePhysicalOrientation: .portrait
        ),
        sha256: String(repeating: "a", count: 64),
        sessionID: "session",
        generation: 1,
        capturedAtMonotonicNanoseconds: 1,
        metadata: .init(protocolVersion: .current, correlationID: "vision")
    )
    var handlers = FakeTrailMCPClient.Handlers()
    handlers.captureScreenImage = { _ in capture }
    return try #require(
        OutputPerceptionTools.definitions(
            client: FakeTrailMCPClient(handlers: handlers),
            environmentDeviceID: "device-a"
        ).first { $0.tool.name == "take_screenshot" }
    )
}

private func imageData(_ result: CallTool.Result) -> Data? {
    for content in result.content {
        if case let .image(data, _, _, _) = content { return Data(base64Encoded: data) }
    }
    return nil
}

private func imageMime(_ result: CallTool.Result) -> String? {
    for content in result.content {
        if case let .image(_, mimeType, _, _) = content { return mimeType }
    }
    return nil
}

/// A phone-like frame: a gradient background, a status bar, and rows of flat cards.
func syntheticScreenPNG(width: Int, height: Int) throws -> Data {
    let context = try #require(
        CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    )
    let gradient = try #require(
        CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
            colors: [CGColor(red: 0.95, green: 0.96, blue: 1, alpha: 1), CGColor(red: 0.8, green: 0.85, blue: 0.95, alpha: 1)] as CFArray,
            locations: [0, 1]
        )
    )
    context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: height), options: [])
    context.setFillColor(CGColor(red: 0.1, green: 0.3, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: height - 220, width: width, height: 220))
    for row in 0..<12 {
        let y = height - 400 - row * 190
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 60, y: y - 150, width: width - 120, height: 150))
        context.setFillColor(CGColor(red: 0.2, green: 0.2, blue: 0.25, alpha: 1))
        context.fill(CGRect(x: 110, y: y - 80, width: 500 + (row % 3) * 120, height: 24))
        context.setFillColor(CGColor(red: 0.6, green: 0.6, blue: 0.65, alpha: 1))
        context.fill(CGRect(x: 110, y: y - 120, width: 350, height: 16))
    }
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(
        CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
    )
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}

private func redPNG() throws -> Data {
    var bytes = [UInt8](repeating: 0, count: 4 * 4 * 4)
    for index in stride(from: 0, to: bytes.count, by: 4) {
        bytes[index] = 255
        bytes[index + 3] = 255
    }
    let image = try #require(
        CGContext(
            data: &bytes,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 16,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage()
    )
    let data = NSMutableData()
    let destination = try #require(
        CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
    )
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}
#endif
