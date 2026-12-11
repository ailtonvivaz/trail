// Vision simulation stays on the Mac (CoreImage).
#if canImport(CoreImage)
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import TrailClient

@Suite("Visual accessibility effect domain")
struct VisualAccessibilityEffectTests {
    private let sample = (red: 0.25, green: 0.5, blue: 0.75)

    @Test("Modes preserve the canonical ordered catalog")
    func orderedModes() {
        #expect(VisualAccessibilityMode.allCases == [
            .normal,
            .blurred,
            .protan,
            .deutan,
            .tritan,
            .grayscale,
        ])
    }

    @Test("Levels accept exactly zero through ten")
    func boundedLevels() {
        #expect(VisualAccessibilityLevel(rawValue: -1) == nil)
        #expect(VisualAccessibilityLevel(rawValue: 0) == .zero)
        #expect(VisualAccessibilityLevel(rawValue: 10) == .ten)
        #expect(VisualAccessibilityLevel(rawValue: 11) == nil)
    }

    @Test("Normal and zero-strength simulations stay out of the renderer")
    func inactiveEffects() {
        #expect(simulation(.normal).resolvedEffect() == .none)
        #expect(simulation(.blurred, blur: .zero).resolvedEffect() == .none)
        #expect(simulation(.protan, severity: .zero).resolvedEffect() == .none)
    }

    @Test("Blur intensity maps linearly to the canonical five-pixel bound")
    func blurMapping() {
        #expect(
            simulation(.blurred, blur: .five).resolvedEffect()
                == .gaussianBlur(standardDeviation: 2.5)
        )
        #expect(
            simulation(.blurred, blur: .ten).resolvedEffect()
                == .gaussianBlur(standardDeviation: 5)
        )
    }

    @Test("Grayscale uses Rec. 709 luminance in linear RGB")
    func grayscaleMatrix() throws {
        let matrix = try #require(colorMatrix(from: simulation(.grayscale).resolvedEffect()))
        #expect(matrix == .grayscale)
        let output = matrix.applying(to: sample)
        #expect(abs(output.red - 0.4649) < 1e-12)
        #expect(abs(output.green - 0.4649) < 1e-12)
        #expect(abs(output.blue - 0.4649) < 1e-12)
    }

    @Test("Machado matrices match independent Colour Science golden vectors")
    func colorVisionGoldens() throws {
        let goldens: [(VisualAccessibilityMode, VisualAccessibilityLevel, (Double, Double, Double))] = [
            (.protan, .five, (0.3510735, 0.49202925, 0.75794875)),
            (.protan, .ten, (0.410712, 0.49617825, 0.76397)),
            (.deutan, .five, (0.32431175, 0.4637185, 0.748387)),
            (.deutan, .ten, (0.3511775, 0.4418315, 0.74517575)),
            (.tritan, .five, (0.23460425, 0.51343675, 0.6846335)),
            (.tritan, .ten, (0.14142325, 0.55650325, 0.57479175)),
        ]

        for (mode, level, expected) in goldens {
            let matrix = try #require(
                colorMatrix(from: simulation(mode, severity: level).resolvedEffect())
            )
            let actual = matrix.applying(to: sample)
            #expect(abs(actual.red - expected.0) < 1e-8)
            #expect(abs(actual.green - expected.1) < 1e-8)
            #expect(abs(actual.blue - expected.2) < 1e-8)
        }
    }

    private func simulation(
        _ mode: VisualAccessibilityMode,
        severity: VisualAccessibilityLevel = .ten,
        blur: VisualAccessibilityLevel = .five
    ) -> VisualAccessibilitySimulation {
        VisualAccessibilitySimulation(
            mode: mode,
            colorSeverity: severity,
            blurIntensity: blur
        )
    }

    private func colorMatrix(from effect: VisualAccessibilityEffect) -> LinearRGBMatrix3x3? {
        guard case let .colorMatrix(matrix) = effect else { return nil }
        return matrix
    }
}

@Suite("Visual accessibility screenshot rendering")
struct VisualAccessibilityRenderingTests {
    @Test("No effect returns the screenshot untouched")
    func noEffectIsIdentity() throws {
        let png = try solidPNG(red: 255, green: 0, blue: 0)
        #expect(try VisualAccessibilityEffect.none.applying(toPNG: png) == png)
    }

    @Test("Protanopia shifts pure red toward the Machado projection and keeps the size")
    func protanRendersColorMatrix() throws {
        let png = try solidPNG(red: 255, green: 0, blue: 0)
        let effect = VisualAccessibilitySimulation(mode: .protan, level: .ten).resolvedEffect()

        let rendered = try effect.applying(toPNG: png)
        let pixel = try centerPixel(rendered)

        #expect(pixel.width == 4 && pixel.height == 4)
        #expect(pixel.red < 200)
        #expect(pixel.green > 40)
    }

    @Test("Blur keeps an opaque image of the same size")
    func blurKeepsSize() throws {
        let png = try solidPNG(red: 0, green: 0, blue: 255)
        let effect = VisualAccessibilitySimulation(mode: .blurred, level: .ten).resolvedEffect()

        let pixel = try centerPixel(try effect.applying(toPNG: png, pixelsPerPoint: 3))

        #expect(pixel.width == 4 && pixel.height == 4)
        #expect(pixel.alpha == 255)
        #expect(pixel.blue > 250)
    }
}

private func solidPNG(red: UInt8, green: UInt8, blue: UInt8) throws -> Data {
    let width = 4
    let height = 4
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for index in stride(from: 0, to: bytes.count, by: 4) {
        bytes[index] = red
        bytes[index + 1] = green
        bytes[index + 2] = blue
        bytes[index + 3] = 255
    }
    let image = try #require(
        CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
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

private func centerPixel(
    _ png: Data
) throws -> (width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8) {
    let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let context = try #require(
        CGContext(
            data: &bytes,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
    )
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    let offset = ((image.height / 2) * image.width + image.width / 2) * 4
    return (
        image.width, image.height, bytes[offset], bytes[offset + 1], bytes[offset + 2],
        bytes[offset + 3]
    )
}
#endif
