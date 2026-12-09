import CoreGraphics
import Foundation
import ImageIO
import SwiftUI

/// A device's frame artwork as the daemon resolves it: the shell around the screen, in points,
/// with the screen's opening and the layers drawn under and over it.
public struct DeviceShell: Sendable, Hashable {
    public enum Role: String, Sendable, Hashable {
        case underlay
        case overlay
        case mask
    }

    public struct Layer: Sendable, Hashable {
        public let role: Role
        /// Masks only: true where the image's alpha is screen, false where it hides the screen.
        public let maskShowsScreen: Bool
        /// The part of the image to draw, in its pixels.
        public let sourceRect: CGRect
        /// Where it goes, in the frame's points.
        public let destinationRect: CGRect
        /// PNG (or any ImageIO format).
        public let data: Data

        public init(role: Role, maskShowsScreen: Bool, sourceRect: CGRect, destinationRect: CGRect, data: Data) {
            self.role = role
            self.maskShowsScreen = maskShowsScreen
            self.sourceRect = sourceRect
            self.destinationRect = destinationRect
            self.data = data
        }
    }

    public let frameSize: CGSize
    /// The screen's opening, in the frame's points (top-left origin).
    public let displayRect: CGRect
    /// top-left, top-right, bottom-right, bottom-left, in points.
    public let cornerRadii: [CGFloat]
    /// Clockwise quarter turns the artwork is drawn at from the panel's portrait.
    public let quarterTurns: Int
    public let layers: [Layer]

    public init(
        frameSize: CGSize,
        displayRect: CGRect,
        cornerRadii: [CGFloat],
        quarterTurns: Int,
        layers: [Layer]
    ) {
        self.frameSize = frameSize
        self.displayRect = displayRect
        self.cornerRadii = cornerRadii
        self.quarterTurns = quarterTurns
        self.layers = layers
    }
}

/// The device's shell in its own portrait (the panel's native buffer layout), as pixels: what is
/// drawn under the screen, the screen's opening as a mask, and what is drawn over it. Rendered
/// once per export from the shell artwork, the way the mirror draws it.
public struct DeviceShellArt: @unchecked Sendable {
    public let size: CGSize
    public let displayRect: CGRect
    public let under: CGImage
    /// Gray, no alpha: white where the screen shows (CoreGraphics clips with it).
    public let mask: CGImage
    public let over: CGImage

    /// `displayPixels`: the native buffer's size, so the screen keeps its own resolution.
    public static func render(shell: DeviceShell, displayPixels: CGSize) -> DeviceShellArt? {
        let turns = ((shell.quarterTurns % 4) + 4) % 4
        let (nativeSize, nativeDisplay) = native(size: shell.frameSize, rect: shell.displayRect, undoing: turns)
        guard nativeDisplay.width > 0, shell.frameSize.width > 0, shell.frameSize.height > 0 else { return nil }
        let scale = displayPixels.width / nativeDisplay.width
        let pixels = CGSize(width: (shell.frameSize.width * scale).rounded(), height: (shell.frameSize.height * scale).rounded())
        let images = Dictionary(
            shell.layers.map { ($0, Self.image($0)) },
            uniquingKeysWith: { first, _ in first }
        )
        func draw(_ layers: [DeviceShell.Layer], into context: CGContext) {
            for layer in layers {
                guard let image = images[layer] ?? nil else { continue }
                context.draw(image, in: flipped(layer.destinationRect, scale: scale, height: pixels.height))
            }
        }
        guard let under = canvas(pixels, { draw(shell.layers.filter { $0.role == .underlay }, into: $0) }),
              let over = canvas(pixels, { draw(shell.layers.filter { $0.role == .overlay }, into: $0) }),
              let opening = canvas(pixels, { context in
                  drawOpening(shell: shell, images: images, scale: scale, height: pixels.height, into: context)
              }),
              let mask = grayMask(rotated(opening, counterclockwise: turns)),
              let nativeUnder = rotated(under, counterclockwise: turns),
              let nativeOver = rotated(over, counterclockwise: turns)
        else { return nil }
        return DeviceShellArt(
            size: CGSize(width: nativeSize.width * scale, height: nativeSize.height * scale),
            displayRect: CGRect(
                x: nativeDisplay.minX * scale,
                y: nativeDisplay.minY * scale,
                width: nativeDisplay.width * scale,
                height: nativeDisplay.height * scale
            ),
            under: nativeUnder,
            mask: mask,
            over: nativeOver
        )
    }

    /// The shell drawn `turns` clockwise quarter turns from its portrait, brought back to it.
    public static func native(size: CGSize, rect: CGRect, undoing turns: Int) -> (CGSize, CGRect) {
        var size = size
        var rect = rect
        // Each clockwise quarter turn maps (x, y) in W×H to (H - y, x) in H×W.
        for _ in 0 ..< ((4 - turns % 4) % 4) {
            rect = CGRect(x: size.height - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
            size = CGSize(width: size.height, height: size.width)
        }
        return (size, rect)
    }

    // MARK: Drawing

    /// The screen's opening in white: its rounded shape, cut by the shell's display masks (shown
    /// where a visible mask is, hidden where an occluding one is), as the mirror masks the video.
    private static func drawOpening(
        shell: DeviceShell,
        images: [DeviceShell.Layer: CGImage?],
        scale: CGFloat,
        height: CGFloat,
        into context: CGContext
    ) {
        let display = flipped(shell.displayRect, scale: scale, height: height)
        let radii = shell.cornerRadii.count == 4 ? shell.cornerRadii : [0, 0, 0, 0]
        // SwiftUI's continuous corners, as the mirror clips the screen; only the path is used.
        let shape = UnevenRoundedRectangle(
            cornerRadii: RectangleCornerRadii(
                topLeading: radii[0] * scale,
                bottomLeading: radii[3] * scale,
                bottomTrailing: radii[2] * scale,
                topTrailing: radii[1] * scale
            ),
            style: .continuous
        ).path(in: CGRect(origin: .zero, size: display.size)).cgPath
        // The path is laid top-down from the display's top-left; the context is y-up.
        var placement = CGAffineTransform(translationX: display.minX, y: display.maxY).scaledBy(x: 1, y: -1)
        context.saveGState()
        if let placed = shape.copy(using: &placement) { context.addPath(placed) }
        context.clip()
        let masks = shell.layers.filter { $0.role == .mask }
        let visible = masks.filter(\.maskShowsScreen)
        if visible.isEmpty {
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(display)
        } else {
            for layer in visible {
                guard let image = images[layer] ?? nil else { continue }
                context.draw(image, in: flipped(layer.destinationRect, scale: scale, height: height))
            }
        }
        context.setBlendMode(.destinationOut)
        for layer in masks where !layer.maskShowsScreen {
            guard let image = images[layer] ?? nil else { continue }
            context.draw(image, in: flipped(layer.destinationRect, scale: scale, height: height))
        }
        // White wherever the screen shows, whatever color the masks were.
        context.setBlendMode(.sourceIn)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(display)
        context.restoreGState()
    }

    /// A frame-space rect (points, top-left origin) in a y-up context of `height` pixels.
    private static func flipped(_ rect: CGRect, scale: CGFloat, height: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX * scale,
            y: height - rect.maxY * scale,
            width: rect.width * scale,
            height: rect.height * scale
        )
    }

    private static func image(_ layer: DeviceShell.Layer) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(layer.data as CFData, nil),
              let original = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            MediaLog.render.debug("Shell layer image unreadable role=\(layer.role, privacy: .private)")
            return nil
        }
        let full = CGRect(x: 0, y: 0, width: original.width, height: original.height)
        let requested = layer.sourceRect.integral.intersection(full)
        guard !requested.isEmpty else { return nil }
        return requested == full ? original : original.cropping(to: requested)
    }

    private static func canvas(_ size: CGSize, _ draw: (CGContext) -> Void) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        draw(context)
        return context.makeImage()
    }

    /// `image` turned `turns` quarter turns counterclockwise on screen.
    private static func rotated(_ image: CGImage?, counterclockwise turns: Int) -> CGImage? {
        guard let image else { return nil }
        guard turns % 4 != 0 else { return image }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let size = turns % 2 == 1 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        return canvas(size) { context in
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.rotate(by: CGFloat(turns) * .pi / 2)
            context.draw(image, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
        }
    }

    private static func grayMask(_ image: CGImage?) -> CGImage? {
        guard let image, let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(bounds)
        context.draw(image, in: bounds)
        return context.makeImage()
    }
}
