import Foundation
import Testing
import TrailRuntime
import TrailTools

@testable import TrailAndroidEmulatorTools

@Suite("Android Camera geometry")
struct AndroidCameraGeometryTests {
    @Test("Measured Emulator safe area keeps only 56.25 percent of source width")
    func measuredSafeArea() {
        let canvas = AndroidCameraCanvas.emulatorDefault

        #expect(canvas.width == 640)
        #expect(canvas.height == 480)
        #expect(canvas.safeArea == CameraFrameRect(x: 0, y: 0, width: 360, height: 480))
    }

    // MARK: - Pure rect math

    @Test("Where a source lands in the canvas", arguments: androidCameraComposeExamples)
    func composeLayout(example: AndroidCameraComposeExample) {
        let layout = AndroidCameraComposeLayout(
            sourceWidth: example.source.width,
            sourceHeight: example.source.height,
            canvas: example.canvas,
            fit: example.fit,
        )

        #expect(layout == example.expected)
    }

    @Test("Thumbnail size", arguments: androidCameraThumbnailExamples)
    func thumbnailLayout(example: AndroidCameraThumbnailExample) {
        let layout = AndroidCameraThumbnailLayout(
            sourceWidth: example.source.width, sourceHeight: example.source.height, maxWidth: example.maxWidth)

        #expect(layout == example.expected)
    }

    // MARK: - Rendering (small canvas: the geometry above is the subject, the pixels only prove it is applied)

    @Test("Contain composition preserves content inside the safe area and leaves the cropped region white")
    func containComposition() throws {
        let canvas = androidCameraTestCanvas
        let input = try AndroidCameraPNG.solid(
            canvas: AndroidCameraCanvas(width: 36, height: 36, background: .black),
        )

        let composed = try AndroidCameraPNG.compose(input, canvas: canvas)

        #expect(AndroidCameraPNG.dimensions(of: composed)?.width == canvas.width)
        #expect(AndroidCameraPNG.dimensions(of: composed)?.height == canvas.height)
        let safeCenter = try AndroidCameraPNG.pixel(in: composed, x: 18, y: 24)
        let croppedRegion = try AndroidCameraPNG.pixel(in: composed, x: 50, y: 24)
        #expect(safeCenter.red == 0)
        #expect(safeCenter.green == 0)
        #expect(safeCenter.blue == 0)
        #expect(croppedRegion.red == 255)
        #expect(croppedRegion.green == 255)
        #expect(croppedRegion.blue == 255)
    }

    @Test("Contain letterboxes while cover fills the safe area without touching cropped region")
    func fitModes() throws {
        let input = try AndroidCameraPNG.solid(
            canvas: AndroidCameraCanvas(width: 36, height: 12, background: .black),
        )

        let contained = try AndroidCameraPNG.compose(input, canvas: androidCameraTestCanvas, fit: .contain)
        let covered = try AndroidCameraPNG.compose(input, canvas: androidCameraTestCanvas, fit: .cover)

        #expect(try AndroidCameraPNG.pixel(in: contained, x: 18, y: 5).red == 255)
        #expect(try AndroidCameraPNG.pixel(in: contained, x: 18, y: 24).red == 0)
        #expect(try AndroidCameraPNG.pixel(in: covered, x: 18, y: 5).red == 0)
        #expect(try AndroidCameraPNG.pixel(in: covered, x: 50, y: 24).red == 255)
    }

    @Test("A thumbnail is encoded at the laid-out size")
    func thumbnailRendersAtLayoutSize() throws {
        let source = try AndroidCameraPNG.solid(
            canvas: AndroidCameraCanvas(width: 8, height: 6, background: .black))

        let thumbnail = try AndroidCameraPNG.thumbnail(source, maxWidth: 1)
        let unchanged = try AndroidCameraPNG.thumbnail(source, maxWidth: 8)

        #expect(AndroidCameraPNG.dimensions(of: thumbnail)?.width == 1)
        #expect(AndroidCameraPNG.dimensions(of: thumbnail)?.height == 1)
        #expect(unchanged == source)
    }

    @Test("Full validation rejects truncated and oversized IHDR data")
    func invalidIHDR() throws {
        let source = try AndroidCameraPNG.solid(
            canvas: AndroidCameraCanvas(width: 2, height: 2, background: .black),
        )
        let truncated = Data(source.prefix(24))
        var oversized = source
        oversized.replaceSubrange(16 ..< 20, with: [0x7F, 0xFF, 0xFF, 0xFF])

        #expect(AndroidCameraPNG.dimensions(of: truncated) == nil)
        #expect(AndroidCameraPNG.dimensions(of: oversized) == nil)
        #expect(throws: TrailError.self) {
            _ = try AndroidCameraPNG.validatedDimensions(of: truncated)
        }
        #expect(throws: TrailError.self) {
            _ = try AndroidCameraPNG.validatedDimensions(of: oversized)
        }
    }

    @Test("Full validation rejects corrupt IDAT data that retains a valid IHDR")
    func corruptCompressedData() throws {
        var source = try AndroidCameraPNG.solid(
            canvas: AndroidCameraCanvas(width: 2, height: 2, background: .black),
        )
        let idat = try #require(source.range(of: Data("IDAT".utf8)))
        let payloadIndex = idat.upperBound
        source[payloadIndex] ^= 0xFF

        let dimensions = try #require(AndroidCameraPNG.dimensions(of: source))
        #expect(dimensions.width == 2)
        #expect(dimensions.height == 2)
        #expect(throws: TrailError.self) {
            _ = try AndroidCameraPNG.validatedDimensions(of: source)
        }
    }
}

// MARK: - Examples

struct AndroidCameraComposeExample: CustomTestStringConvertible, Sendable {
    let name: String
    let source: (width: Int, height: Int)
    let canvas: AndroidCameraCanvas
    let fit: CameraSourceFit
    let expected: AndroidCameraComposeLayout

    var testDescription: String { name }
}

// Scales are powers of two or whole numbers, so every expected value is exact in floating point.
let androidCameraComposeExamples: [AndroidCameraComposeExample] = [
    AndroidCameraComposeExample(
        name: "Contain: a wide source letterboxes in the Emulator canvas",
        source: (360, 90), canvas: .emulatorDefault, fit: .contain,
        expected: AndroidCameraComposeLayout(
            scale: 1, drawWidth: 360, drawHeight: 90, offsetX: 0, offsetY: 195, sampleX: 0, sampleY: 0),
    ),
    AndroidCameraComposeExample(
        name: "Contain: a wide source letterboxes in a small canvas",
        source: (36, 12), canvas: androidCameraTestCanvas, fit: .contain,
        expected: AndroidCameraComposeLayout(
            scale: 1, drawWidth: 36, drawHeight: 12, offsetX: 0, offsetY: 18, sampleX: 0, sampleY: 0),
    ),
    AndroidCameraComposeExample(
        name: "Cover: a wide source fills the safe area and crops its sides",
        source: (36, 12), canvas: androidCameraTestCanvas, fit: .cover,
        expected: AndroidCameraComposeLayout(
            scale: 4, drawWidth: 36, drawHeight: 48, offsetX: 0, offsetY: 0, sampleX: 13.5, sampleY: 0),
    ),
    AndroidCameraComposeExample(
        name: "Contain: a square source is limited by the safe-area width",
        source: (36, 36), canvas: androidCameraTestCanvas, fit: .contain,
        expected: AndroidCameraComposeLayout(
            scale: 1, drawWidth: 36, drawHeight: 36, offsetX: 0, offsetY: 6, sampleX: 0, sampleY: 0),
    ),
    AndroidCameraComposeExample(
        name: "Contain: a source larger than the safe area shrinks",
        source: (72, 96), canvas: androidCameraTestCanvas, fit: .contain,
        expected: AndroidCameraComposeLayout(
            scale: 0.5, drawWidth: 36, drawHeight: 48, offsetX: 0, offsetY: 0, sampleX: 0, sampleY: 0),
    ),
    AndroidCameraComposeExample(
        name: "Contain: a one-pixel source grows to the safe-area width",
        source: (1, 1), canvas: androidCameraTestCanvas, fit: .contain,
        expected: AndroidCameraComposeLayout(
            scale: 36, drawWidth: 36, drawHeight: 36, offsetX: 0, offsetY: 6, sampleX: 0, sampleY: 0),
    ),
    AndroidCameraComposeExample(
        name: "Cover: a one-pixel source never draws past the safe area",
        source: (1, 1), canvas: androidCameraTestCanvas, fit: .cover,
        expected: AndroidCameraComposeLayout(
            scale: 48, drawWidth: 36, drawHeight: 48, offsetX: 0, offsetY: 0, sampleX: 0.125, sampleY: 0),
    ),
]

struct AndroidCameraThumbnailExample: CustomTestStringConvertible, Sendable {
    let name: String
    let source: (width: Int, height: Int)
    let maxWidth: Int
    let expected: AndroidCameraThumbnailLayout?

    var testDescription: String { name }
}

let androidCameraThumbnailExamples: [AndroidCameraThumbnailExample] = [
    AndroidCameraThumbnailExample(
        name: "The smallest supported width keeps one positive pixel",
        source: (640, 480), maxWidth: 1,
        expected: AndroidCameraThumbnailLayout(step: 640, width: 1, height: 1)),
    AndroidCameraThumbnailExample(
        name: "Half width samples every second pixel",
        source: (640, 480), maxWidth: 320,
        expected: AndroidCameraThumbnailLayout(step: 2, width: 320, height: 240)),
    AndroidCameraThumbnailExample(
        name: "A width that does not divide the source rounds the step up",
        source: (640, 480), maxWidth: 300,
        expected: AndroidCameraThumbnailLayout(step: 3, width: 214, height: 160)),
    AndroidCameraThumbnailExample(
        name: "One pixel under the source width still halves",
        source: (640, 480), maxWidth: 639,
        expected: AndroidCameraThumbnailLayout(step: 2, width: 320, height: 240)),
    AndroidCameraThumbnailExample(
        name: "A very flat source keeps at least one row",
        source: (100, 3), maxWidth: 1,
        expected: AndroidCameraThumbnailLayout(step: 100, width: 1, height: 1)),
    AndroidCameraThumbnailExample(
        name: "A source exactly at the maximum is returned unchanged",
        source: (640, 480), maxWidth: 640, expected: nil),
    AndroidCameraThumbnailExample(
        name: "A source narrower than the maximum is returned unchanged",
        source: (640, 480), maxWidth: 1000, expected: nil),
]
