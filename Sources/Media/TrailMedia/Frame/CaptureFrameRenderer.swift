import CoreGraphics
import CoreImage
import Foundation

/// Draws one picture of a framed Capture on the GPU: the raw panel inside the shell's opening, the
/// actions over the screen as the mirror shows them, the whole device turned the way it was held,
/// on the chosen background, and what the screen reader said at the bottom (`VideoCaptionStrips`). The preview, the export and the grid all draw through it, so what
/// the inspector plays is what the file holds.
public struct CaptureFrameRenderer: Sendable {
    public static let context = CIContext(options: [.cacheIntermediates: false, .name: "TrailClip"])
    /// Long side cap: a 4K-class file is plenty for a phone, and H.264 stops at 4096.
    public static let maximumLongSide = 2_880.0

    public let canvas: CGSize
    private let size: CGSize
    /// The screen's opening in device space (pixels, y up).
    private let display: CGRect
    private let under: CIImage
    private let over: CIImage
    private let mask: CIImage
    private let backdrop: CIImage
    private let timeline: VideoTimeline
    private let style: CaptureStyle
    private let captions: VideoCaptionStrips?
    /// The captions as drawn, a long one in several parts, for the subtitle track to say the same.
    var captionParts: [VideoCaption] { captions?.captions ?? [] }

    /// `captions`: what the screen reader said, drawn over the picture; empty draws none.
    public init(
        art: DeviceShellArt,
        timeline: VideoTimeline,
        style: CaptureStyle,
        durationNanoseconds: UInt64,
        captions: [VideoCaption] = []
    ) {
        size = art.size
        display = CGRect(
            x: art.displayRect.minX,
            y: art.size.height - art.displayRect.maxY,
            width: art.displayRect.width,
            height: art.displayRect.height
        )
        under = CIImage(cgImage: art.under)
        over = CIImage(cgImage: art.over)
        mask = CIImage(cgImage: art.mask)
        self.timeline = timeline
        self.style = style
        let canvas = Self.canvasSize(art: art, timeline: timeline, style: style, duration: durationNanoseconds)
        self.canvas = canvas
        self.captions = VideoCaptionStrips(captions: captions, canvas: canvas)
        let bounds = CGRect(origin: .zero, size: canvas)
        switch style.background {
        case let .color(color):
            backdrop = CIImage(color: CIColor(red: color.red, green: color.green, blue: color.blue)).cropped(to: bounds)
        case .none:
            backdrop = CIImage(color: .clear).cropped(to: bounds)
        }
    }

    /// The device's box in the hold it was in for longest, plus the padding, stretched to the
    /// chosen proportion; capped.
    public static func canvasSize(art: DeviceShellArt, timeline: VideoTimeline, style: CaptureStyle, duration: UInt64) -> CGSize {
        var sideways: UInt64 = 0
        for (index, hold) in timeline.holds.enumerated() where hold.turns % 2 == 1 {
            let end = index + 1 < timeline.holds.count ? timeline.holds[index + 1].t : duration
            sideways += end > hold.t ? end - hold.t : 0
        }
        let box = sideways * 2 > duration
            ? CGSize(width: art.size.height, height: art.size.width)
            : art.size
        var padded = CGSize(
            width: box.width / (1 - 2 * style.padding),
            height: box.height / (1 - 2 * style.padding)
        )
        let ratio = style.aspect.ratio
        padded = padded.width / padded.height < ratio
            ? CGSize(width: padded.height * ratio, height: padded.height)
            : CGSize(width: padded.width, height: padded.width / ratio)
        let cap = min(1, maximumLongSide / max(padded.width, padded.height))
        return CGSize(
            width: (padded.width * cap / 2).rounded() * 2,
            height: (padded.height * cap / 2).rounded() * 2
        )
    }

    /// The picture at `t` (nanoseconds from the video's start), cropped to the canvas, y up.
    /// `screen` is the raw panel as decoded (native buffer layout, upright in its own pixels).
    public func image(screen: CIImage?, at t: UInt64) -> CIImage {
        let bounds = CGRect(origin: .zero, size: canvas)
        var panel = screen.map { screen in
            screen.transformed(by: CGAffineTransform(
                scaleX: display.width / screen.extent.width,
                y: display.height / screen.extent.height
            ))
            .transformed(by: CGAffineTransform(
                translationX: display.minX - screen.extent.minX * display.width / screen.extent.width,
                y: display.minY - screen.extent.minY * display.height / screen.extent.height
            ))
        } ?? CIImage(color: .black).cropped(to: display)
        if style.showsTouches, let touches = touchLayer(at: t) {
            panel = touches.composited(over: panel)
        }
        let masked = panel.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: mask,
        ])
        let device = over.composited(over: masked.composited(over: under))

        let angle = timeline.heldAngle(at: t) * .pi / 180
        let inner = CGSize(width: canvas.width * (1 - 2 * style.padding), height: canvas.height * (1 - 2 * style.padding))
        let box = CGSize(
            width: abs(size.width * cos(angle)) + abs(size.height * sin(angle)),
            height: abs(size.width * sin(angle)) + abs(size.height * cos(angle))
        )
        let fit = min(inner.width / box.width, inner.height / box.height)
        // Turned about its center; clockwise on screen is negative with y up.
        let placement = CGAffineTransform(translationX: -size.width / 2, y: -size.height / 2)
            .concatenating(CGAffineTransform(scaleX: fit, y: fit))
            .concatenating(CGAffineTransform(rotationAngle: -angle))
            .concatenating(CGAffineTransform(translationX: canvas.width / 2, y: canvas.height / 2))
        let picture = device.transformed(by: placement, highQualityDownsample: true)
            .composited(over: backdrop)
        let cropped = picture.cropped(to: bounds)
        return captions?.composite(at: Double(t) / 1e9, over: cropped) ?? cropped
    }

    public func cgImage(screen: CIImage?, at t: UInt64) -> CGImage? {
        Self.context.createCGImage(
            image(screen: screen, at: t),
            from: CGRect(origin: .zero, size: canvas),
            format: .BGRA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        )
    }

    // MARK: Actions

    /// The touch layer is drawn at this share of the screen's pixels, then scaled up.
    private static let touchScale = 0.5

    /// The touches under way at `t` (`TouchTrail`), over the screen. Nil when none shows.
    private func touchLayer(at t: UInt64) -> CIImage? {
        let touches = timeline.touchTrails(at: t)
        guard !touches.isEmpty else { return nil }
        let scale = Self.touchScale
        let width = Int((display.width * scale).rounded())
        let height = Int((display.height * scale).rounded())
        guard width > 0, height > 0,
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else { return nil }
        // The panel's native layout, y down, in the layer's pixels.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        let accent = style.touchColor
        let color = CGColor(srgbRed: accent.red, green: accent.green, blue: accent.blue, alpha: 1)
        for touch in touches {
            touch.draw(in: context, width: Double(width), height: Double(height), color: color)
        }
        guard let image = context.makeImage() else { return nil }
        return CIImage(cgImage: image)
            .transformed(by: CGAffineTransform(scaleX: display.width / CGFloat(width), y: display.height / CGFloat(height)))
            .transformed(by: CGAffineTransform(translationX: display.minX, y: display.minY))
    }
}

extension VideoTimeline.Action {
    /// From the finger going down to it lifting.
    public var lengthNanoseconds: UInt64 {
        max(durationMilliseconds, points.last?.ms ?? 0) * 1_000_000
    }

    /// When each finger of the action goes down, in nanoseconds after it starts: a double tap
    /// plays its path twice.
    public var fingerStarts: [UInt64] {
        name == "doubleTap" ? [0, UInt64(TouchTrail.doubleTapGapSeconds * 1e9)] : [0]
    }

    /// The recorded points as a touch path (`TouchTrail.replaying`).
    public var touchPath: [TouchTrail.PathPoint] {
        points.map { TouchTrail.PathPoint(point: CGPoint(x: $0.x, y: $0.y), seconds: Double($0.ms) / 1000) }
    }
}
