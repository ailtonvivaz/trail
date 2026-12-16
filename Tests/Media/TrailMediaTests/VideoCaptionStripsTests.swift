import AVFoundation
import CoreImage
import CoreText
import CoreVideo
import Foundation
import Testing
@testable import TrailMedia

/// The screen reader's captions drawn on a video's picture: when each shows, where the strip sits,
/// and that every path (a picture in place, the raw screen's composition) draws it.
@Suite("Video caption strips")
struct VideoCaptionStripsTests {
    private static let captions = [
        VideoCaption(text: "Mapas, Widget", start: 1, end: 2),
        VideoCaption(text: "Calendário", start: 2.5, end: 4),
    ]

    @Test("a caption shows from its start to its end, and nothing shows between captions")
    func timing() throws {
        let strips = try #require(VideoCaptionStrips(captions: Self.captions, canvas: CGSize(width: 400, height: 800)))
        #expect(strips.caption(at: 0.5) == nil)
        #expect(strips.caption(at: 1) == 0)
        #expect(strips.caption(at: 1.99) == 0)
        #expect(strips.caption(at: 2) == nil)
        #expect(strips.caption(at: 3) == 1)
        #expect(strips.caption(at: 4) == nil)
        #expect(strips.changes == [1, 2, 2.5, 4])
    }

    @Test("nothing to draw without captions, or with only empty ones")
    func nothingToDraw() {
        #expect(VideoCaptionStrips(captions: [], canvas: CGSize(width: 400, height: 800)) == nil)
        #expect(VideoCaptionStrips(captions: [VideoCaption(text: "  ", start: 0, end: 1)], canvas: CGSize(width: 400, height: 800)) == nil)
    }

    @Test("the strip sits centered at the bottom, inside the canvas's width")
    func placement() throws {
        let canvas = CGSize(width: 1_206, height: 2_622)
        let strips = try #require(VideoCaptionStrips(captions: Self.captions, canvas: canvas))
        let strip = try #require(strips.strip(at: 1.5))
        #expect(abs(strip.frame.midX - canvas.width / 2) <= 1)
        #expect(abs(strip.frame.minY - canvas.height * VideoCaptionStrips.bottomShare) <= 1)
        #expect(strip.frame.width <= canvas.width * VideoCaptionStrips.widthShare + 1)
        #expect(strip.frame.height < canvas.height / 4)
    }

    @Test("a long caption takes at most two lines, each within the width")
    func longCaption() {
        let text = String(repeating: "Toque duas vezes para abrir o cartão de embarque. ", count: 12)
        let font = CTFontCreateWithName("Helvetica" as CFString, 20, nil)
        let attributes = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        let lines = VideoCaptionStrips.lines(
            NSAttributedString(string: text, attributes: attributes),
            ellipsis: NSAttributedString(string: "…", attributes: attributes),
            width: 300
        )
        #expect(lines.count == VideoCaptionStrips.maximumLines)
        for line in lines {
            let width = CTLineGetTypographicBounds(line, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth(line)
            #expect(width <= 300.5)
        }
    }

    @Test("drawn on a picture in place: dark under the caption, untouched elsewhere and between captions")
    func drawsOnPicture() throws {
        let canvas = CGSize(width: 200, height: 400)
        let strips = try #require(VideoCaptionStrips(captions: Self.captions, canvas: canvas))
        let strip = try #require(strips.strip(at: 1.5))
        let during = try Self.white(canvas)
        strips.draw(at: 1.5, on: during)
        // CoreVideo rows run from the top; the strip's frame is y up.
        // In the strip's side padding, halfway up: never under a letter or a rounded corner.
        let corner = (x: Int(strip.frame.minX) + 3, y: Int(canvas.height - strip.frame.midY))
        #expect(Self.green(during, x: corner.x, y: corner.y) < 100)
        #expect(Self.green(during, x: 100, y: 20) == 255)
        let between = try Self.white(canvas)
        strips.draw(at: 2.2, on: between)
        #expect(Self.green(between, x: corner.x, y: corner.y) == 255)
    }

    @Test("the raw screen's composition draws the captions over the screen at its own size")
    func rawScreenComposition() throws {
        let canvas = CGSize(width: 200, height: 400)
        let strips = try #require(VideoCaptionStrips(captions: Self.captions, canvas: canvas))
        let strip = try #require(strips.strip(at: 1.5))
        let instruction = VideoCompositionInstruction(
            trackID: 1,
            timeRange: CMTimeRange(start: .zero, duration: CMTime(value: 5, timescale: 1)),
            captions: strips
        )
        let screen = CIImage(color: .white).cropped(to: CGRect(origin: .zero, size: canvas))
        let point = CGPoint(x: strip.frame.minX + 3, y: strip.frame.midY)
        #expect(Self.green(instruction.image(screen: screen, at: 1_500_000_000), at: point) < 100)
        #expect(Self.green(instruction.image(screen: screen, at: 2_200_000_000), at: point) == 255)
        #expect(instruction.canvas == canvas)
    }

    @Test("a stretch in the other orientation is shown whole, letterboxed, in the raw screen's composition")
    func rawScreenTurned() throws {
        let canvas = CGSize(width: 200, height: 400)
        let strips = try #require(VideoCaptionStrips(captions: Self.captions, canvas: canvas))
        let instruction = VideoCompositionInstruction(
            trackID: 1,
            timeRange: CMTimeRange(start: .zero, duration: CMTime(value: 5, timescale: 1)),
            captions: strips
        )
        // A 400 × 200 landscape screen fits as 200 × 100, 150 from the bottom.
        let screen = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 400, height: 200))
        let image = instruction.image(screen: screen, at: 2_200_000_000)
        #expect(image.extent == CGRect(origin: .zero, size: canvas))
        #expect(Self.green(image, at: CGPoint(x: 5, y: 200)) == 255)
        #expect(Self.green(image, at: CGPoint(x: 195, y: 200)) == 255)
        #expect(Self.green(image, at: CGPoint(x: 100, y: 100)) == 0)
        #expect(Self.green(image, at: CGPoint(x: 100, y: 300)) == 0)
    }

    // MARK: Helpers

    private static func white(_ size: CGSize) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &buffer)
        let picture = try #require(buffer)
        CVPixelBufferLockBaseAddress(picture, [])
        memset(CVPixelBufferGetBaseAddress(picture), 0xFF, CVPixelBufferGetBytesPerRow(picture) * Int(size.height))
        CVPixelBufferUnlockBaseAddress(picture, [])
        return picture
    }

    /// The green byte of a 32BGRA picture at `x`, `y` (rows from the top).
    private static func green(_ buffer: CVPixelBuffer, x: Int, y: Int) -> UInt8 {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        return base[y * CVPixelBufferGetBytesPerRow(buffer) + x * 4 + 1]
    }

    /// The green byte of an image at `point` (y up).
    private static func green(_ image: CIImage, at point: CGPoint) -> UInt8 {
        var pixel = [UInt8](repeating: 0, count: 4)
        CaptureFrameRenderer.context.render(
            image,
            toBitmap: &pixel,
            rowBytes: 4,
            bounds: CGRect(x: point.x, y: point.y, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        )
        return pixel[1]
    }
}
