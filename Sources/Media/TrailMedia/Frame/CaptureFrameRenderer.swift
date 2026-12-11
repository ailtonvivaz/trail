import CoreGraphics
import CoreImage
import Foundation

/// Draws one picture of a framed Capture on the GPU: the raw panel inside the shell's opening, the
/// actions over the screen as the mirror shows them, the whole device turned the way it was held,
/// on the chosen background. The preview, the export and the grid all draw through it, so what
/// the inspector plays is what the file holds.
public struct CaptureFrameRenderer: Sendable {
    public static let context = CIContext(options: [.cacheIntermediates: false, .name: "TrailClip"])
    /// Long side cap (`CaptureFrameGeometry`).
    public static let maximumLongSide = CaptureFrameGeometry.maximumLongSide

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

    public init(art: DeviceShellArt, timeline: VideoTimeline, style: CaptureStyle, durationNanoseconds: UInt64) {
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
        CaptureFrameGeometry.canvasSize(deviceSize: art.size, holds: timeline.holds, style: style, durationNanoseconds: duration)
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
        let fit = CaptureFrameGeometry.fit(deviceSize: size, angle: angle, canvas: canvas, padding: style.padding)
        // Turned about its center; clockwise on screen is negative with y up.
        let placement = CGAffineTransform(translationX: -size.width / 2, y: -size.height / 2)
            .concatenating(CGAffineTransform(scaleX: fit, y: fit))
            .concatenating(CGAffineTransform(rotationAngle: -angle))
            .concatenating(CGAffineTransform(translationX: canvas.width / 2, y: canvas.height / 2))
        return device.transformed(by: placement, highQualityDownsample: true)
            .composited(over: backdrop)
            .cropped(to: bounds)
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
