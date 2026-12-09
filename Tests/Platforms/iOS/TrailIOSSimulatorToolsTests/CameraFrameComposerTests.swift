import CoreGraphics
import Foundation
import Testing
@testable import TrailIOSSimulatorTools

@Suite("Camera frame composition")
struct CameraFrameComposerTests {
    @Test("Canonical sensor is 4:3 in the screen orientation with a centered safe area")
    func canonicalGeometry() throws {
        let portrait = try CameraPixelGeometry.cameraSensor(
            screenWidth: 390,
            screenHeight: 844,
            longSide: 1_440
        )
        #expect(portrait.width == 1_080)
        #expect(portrait.height == 1_440)
        #expect(portrait.safeArea.width < portrait.width)
        #expect(portrait.safeArea.height == portrait.height)
        #expect(portrait.safeArea.x == (portrait.width - portrait.safeArea.width) / 2)

        let landscape = try CameraPixelGeometry.cameraSensor(
            screenWidth: 844,
            screenHeight: 390,
            longSide: 1_440
        )
        #expect(landscape.width == 1_440)
        #expect(landscape.height == 1_080)
    }

    @Test("Contain touches the sensor edges while cover fills the full sensor")
    func containAndCover() throws {
        let source = try solidImage(width: 4, height: 2, red: 255, green: 0, blue: 0)
        let geometry = try CameraPixelGeometry(
            width: 8,
            height: 8,
            safeArea: .init(x: 2, y: 1, width: 4, height: 6)
        )

        let contain = try CameraFrameComposer.compose(source, geometry: geometry, fit: .contain)
        #expect(contain.content == .init(x: 0, y: 2, width: 8, height: 4))
        #expect(pixel(in: contain.bgra, width: 8, x: 0, y: 0) == [0, 0, 0, 255])
        #expect(pixel(in: contain.bgra, width: 8, x: 0, y: 2) == [0, 0, 255, 255])
        #expect(pixel(in: contain.bgra, width: 8, x: 7, y: 5) == [0, 0, 255, 255])

        let cover = try CameraFrameComposer.compose(source, geometry: geometry, fit: .cover)
        #expect(cover.content == .init(x: -4, y: 0, width: 16, height: 8))
        #expect(pixel(in: cover.bgra, width: 8, x: 0, y: 0) == [0, 0, 255, 255])
        #expect(pixel(in: cover.bgra, width: 8, x: 7, y: 7) == [0, 0, 255, 255])
    }

    @Test("Row 0 of the published buffer is the top of the picture")
    func publishedBufferIsTopFirst() throws {
        // 2x2: top row red, bottom row blue (RGBA source, row 0 = top).
        let red: [UInt8] = [255, 0, 0, 255]
        let blue: [UInt8] = [0, 0, 255, 255]
        let source = try image(width: 2, height: 2, rgba: red + red + blue + blue)
        let geometry = try CameraPixelGeometry(
            width: 4,
            height: 4,
            safeArea: .init(x: 0, y: 0, width: 4, height: 4)
        )
        let frame = try CameraFrameComposer.compose(source, geometry: geometry, fit: .contain)
        #expect(pixel(in: frame.bgra, width: 4, x: 0, y: 0) == [0, 0, 255, 255])
        #expect(pixel(in: frame.bgra, width: 4, x: 3, y: 0) == [0, 0, 255, 255])
        #expect(pixel(in: frame.bgra, width: 4, x: 0, y: 3) == [255, 0, 0, 255])
        #expect(pixel(in: frame.bgra, width: 4, x: 3, y: 3) == [255, 0, 0, 255])
    }

    @Test("Contain content rect stays top-left anchored and upright inside the full sensor")
    func containContentRectIsTopFirst() throws {
        // 2x2 source: top-left green, rest red.
        let g: [UInt8] = [0, 255, 0, 255]
        let r: [UInt8] = [255, 0, 0, 255]
        let source = try image(width: 2, height: 2, rgba: g + r + r + r)
        let geometry = try CameraPixelGeometry(
            width: 8,
            height: 16,
            safeArea: .init(x: 2, y: 0, width: 4, height: 16)
        )
        let frame = try CameraFrameComposer.compose(source, geometry: geometry, fit: .contain)
        #expect(frame.content == .init(x: 0, y: 4, width: 8, height: 8))
        #expect(pixel(in: frame.bgra, width: 8, x: 0, y: 0) == [0, 0, 0, 255])
        #expect(pixel(in: frame.bgra, width: 8, x: 0, y: 4) == [0, 255, 0, 255])
        #expect(pixel(in: frame.bgra, width: 8, x: 7, y: 11) == [0, 0, 255, 255])
        #expect(pixel(in: frame.bgra, width: 8, x: 0, y: 11) == [0, 0, 255, 255])
    }

    @Test("Mirror swaps left and right inside the content rect and leaves the letterbox alone")
    func mirrorFlipsContentOnly() throws {
        // 2x1 source: left red, right blue.
        let red: [UInt8] = [255, 0, 0, 255]
        let blue: [UInt8] = [0, 0, 255, 255]
        let source = try image(width: 2, height: 1, rgba: red + blue)
        let geometry = try CameraPixelGeometry(
            width: 8,
            height: 8,
            safeArea: .init(x: 2, y: 0, width: 4, height: 8)
        )

        let plain = try CameraFrameComposer.compose(source, geometry: geometry, fit: .contain)
        #expect(plain.content == .init(x: 0, y: 2, width: 8, height: 4))
        #expect(pixel(in: plain.bgra, width: 8, x: 0, y: 2) == [0, 0, 255, 255])
        #expect(pixel(in: plain.bgra, width: 8, x: 7, y: 2) == [255, 0, 0, 255])

        let mirrored = try CameraFrameComposer.compose(source, geometry: geometry, fit: .contain, mirror: true)
        #expect(mirrored.content == plain.content)
        #expect(pixel(in: mirrored.bgra, width: 8, x: 0, y: 2) == [255, 0, 0, 255])
        #expect(pixel(in: mirrored.bgra, width: 8, x: 7, y: 2) == [0, 0, 255, 255])
        // The letterbox (outside the content rect) stays black, and rows keep their order.
        #expect(pixel(in: mirrored.bgra, width: 8, x: 3, y: 0) == [0, 0, 0, 255])
        #expect(pixel(in: mirrored.bgra, width: 8, x: 3, y: 7) == [0, 0, 0, 255])
    }

    private func image(width: Int, height: Int, rgba: [UInt8]) throws -> CGImage {
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else { throw CameraFrameComposer.CompositionError.allocationFailed }
        return image
    }

    private func solidImage(
        width: Int,
        height: Int,
        red: UInt8,
        green: UInt8,
        blue: UInt8
    ) throws -> CGImage {
        let rgba = Data(
            (0 ..< width * height).flatMap { _ in [red, green, blue, UInt8(255)] }
        )
        guard let provider = CGDataProvider(data: rgba as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else { throw CameraFrameComposer.CompositionError.allocationFailed }
        return image
    }

    private func pixel(in data: Data, width: Int, x: Int, y: Int) -> [UInt8] {
        let offset = (y * width + x) * 4
        return Array(data[offset ..< offset + 4])
    }
}
