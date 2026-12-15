import CoreGraphics
import CoreImage
import CoreText
import CoreVideo
import Foundation

/// What the screen reader said, drawn on a video's picture: one caption at a time, white on a dark
/// strip centered at the bottom, as a film's subtitles. Every export and the inspector's preview draw
/// through it, so the strip looks the same everywhere.
///
/// Sizes follow the canvas, so a phone's screen and a framed 4K canvas read alike. A caption takes
/// at most `maximumLines` lines; a longer one is cut with an ellipsis (the subtitle track keeps the
/// whole text). Each caption is laid out once and kept.
public final class VideoCaptionStrips: @unchecked Sendable {
    /// One caption drawn: its picture and where it goes on the canvas (pixels, y up).
    public struct Strip: @unchecked Sendable {
        public let image: CGImage
        public let frame: CGRect
    }

    public static let maximumLines = 2
    /// The text's size, as a share of the canvas's short side.
    static let textShare = 0.04
    /// The strip's widest, as a share of the canvas's width.
    static let widthShare = 0.85
    /// The gap under the strip, as a share of the canvas's height.
    static let bottomShare = 0.04
    static let minimumTextSize = 12.0

    public let captions: [VideoCaption]
    public let canvas: CGSize
    private let lock = NSLock()
    private var strips: [Int: Strip?] = [:]

    /// Nil when there is nothing to draw.
    public init?(captions: [VideoCaption], canvas: CGSize) {
        let shown = captions
            .filter { $0.end > $0.start && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.start < $1.start }
        guard !shown.isEmpty, canvas.width >= 1, canvas.height >= 1 else { return nil }
        self.captions = shown
        self.canvas = canvas
    }

    /// The caption said at `seconds` of the video, if any.
    public func caption(at seconds: Double) -> Int? {
        captions.lastIndex { $0.start <= seconds && seconds < $0.end }
    }

    /// The times (seconds) at which the drawn caption appears, changes or goes, in order. An
    /// export that writes a picture only when the screen changed writes one at each, too.
    public var changes: [Double] {
        Array(Set(captions.flatMap { [$0.start, $0.end] })).sorted()
    }

    /// The strip drawn at `seconds`; nil while nothing is said.
    public func strip(at seconds: Double) -> Strip? {
        guard let index = caption(at: seconds) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let kept = strips[index] { return kept }
        let made = Self.strip(captions[index].text, canvas: canvas)
        strips[index] = made
        return made
    }

    /// Draws the caption said at `seconds` into `context`, which covers the canvas with y up (a
    /// bitmap context over a picture's pixels).
    public func draw(at seconds: Double, in context: CGContext) {
        guard let strip = strip(at: seconds) else { return }
        context.draw(strip.image, in: strip.frame)
    }

    /// Draws the caption said at `seconds` on a 32BGRA picture of the canvas's size, in place.
    public func draw(at seconds: Double, on buffer: CVPixelBuffer) {
        guard let strip = strip(at: seconds) else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: CVPixelBufferGetBaseAddress(buffer),
                  width: CVPixelBufferGetWidth(buffer),
                  height: CVPixelBufferGetHeight(buffer),
                  bitsPerComponent: 8,
                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else {
            MediaLog.render.debug("Video caption not drawn: the picture is not 32BGRA")
            return
        }
        context.draw(strip.image, in: strip.frame)
    }

    /// `image` (the canvas, y up) with the caption said at `seconds` over it. Blended in sRGB, as
    /// `draw` blends, so the strip has the same shade in every export: Core Image otherwise blends
    /// in linear light, which leaves it lighter.
    public func composite(at seconds: Double, over image: CIImage) -> CIImage {
        guard let strip = strip(at: seconds) else { return image }
        let caption = CIImage(cgImage: strip.image)
            .transformed(by: CGAffineTransform(translationX: strip.frame.minX, y: strip.frame.minY))
            .applyingFilter("CILinearToSRGBToneCurve")
        return caption
            .composited(over: image.applyingFilter("CILinearToSRGBToneCurve"))
            .applyingFilter("CISRGBToneCurveToLinear")
            .cropped(to: image.extent)
    }

    // MARK: Layout

    static func strip(_ text: String, canvas: CGSize) -> Strip? {
        let size = max(minimumTextSize, min(canvas.width, canvas.height) * textShare)
        let font = Self.font(size: size)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ]
        let horizontal = (size * 0.6).rounded()
        let vertical = (size * 0.35).rounded()
        let widest = canvas.width * widthShare - 2 * horizontal
        guard widest > size else { return nil }
        let lines = lines(
            NSAttributedString(string: text.trimmingCharacters(in: .whitespacesAndNewlines), attributes: attributes),
            ellipsis: NSAttributedString(string: "…", attributes: attributes),
            width: widest
        )
        guard !lines.isEmpty else { return nil }
        let ascent = CTFontGetAscent(font)
        let descent = CTFontGetDescent(font)
        let lineHeight = (ascent + descent + CTFontGetLeading(font)).rounded(.up)
        let widths = lines.map { min(widest, CTLineGetTypographicBounds($0, nil, nil, nil) - CTLineGetTrailingWhitespaceWidth($0)) }
        let width = Int(((widths.max() ?? 0) + 2 * horizontal).rounded(.up))
        let height = Int((Double(lines.count) * lineHeight + 2 * vertical).rounded(.up))
        guard width > 0, height > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else { return nil }
        let box = CGRect(x: 0, y: 0, width: width, height: height)
        context.addPath(CGPath(roundedRect: box, cornerWidth: size * 0.4, cornerHeight: size * 0.4, transform: nil))
        context.setFillColor(CGColor(gray: 0, alpha: 0.75))
        context.fillPath()
        for (index, line) in lines.enumerated() {
            let baseline = Double(height) - vertical - ascent - Double(index) * lineHeight
            context.textPosition = CGPoint(x: ((Double(width) - widths[index]) / 2).rounded(), y: baseline.rounded())
            CTLineDraw(line, context)
        }
        guard let image = context.makeImage() else { return nil }
        let frame = CGRect(
            x: ((canvas.width - Double(width)) / 2).rounded(),
            y: (canvas.height * bottomShare).rounded(),
            width: Double(width),
            height: Double(height)
        )
        return Strip(image: image, frame: frame)
    }

    /// The text broken into at most `maximumLines` lines of `width`; the last one ends in an
    /// ellipsis when text is left over.
    static func lines(_ text: NSAttributedString, ellipsis: NSAttributedString, width: Double) -> [CTLine] {
        let typesetter = CTTypesetterCreateWithAttributedString(text)
        let length = text.length
        var lines: [CTLine] = []
        var start = 0
        while start < length, lines.count < maximumLines {
            let count = CTTypesetterSuggestLineBreak(typesetter, start, width)
            guard count > 0 else { break }
            if lines.count == maximumLines - 1, start + count < length {
                let rest = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: length - start))
                let token = CTLineCreateWithAttributedString(ellipsis)
                // Core Text may let the ellipsis run a little past the width it is given.
                let room = width - CTLineGetTypographicBounds(token, nil, nil, nil)
                lines.append(
                    CTLineCreateTruncatedLine(rest, room, .end, token)
                        ?? CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
                )
                break
            }
            lines.append(CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count)))
            start += count
        }
        return lines
    }

    private static func font(size: Double) -> CTFont {
        let system = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let semibold = CTFontDescriptorCreateCopyWithAttributes(
            CTFontCopyFontDescriptor(system),
            [kCTFontTraitsAttribute: [kCTFontWeightTrait: 0.3]] as CFDictionary
        )
        return CTFontCreateWithFontDescriptor(semibold, size, nil)
    }
}
