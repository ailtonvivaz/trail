import CoreGraphics
import SwiftUI
import TrailMedia
import TrailMirror

/// The touch pointer's picture: the ring `TouchTrail` draws under the finger, a round dot at the
/// hot spot so a small target can still be aimed at, and the same quiet halo as the drawn ring
/// (`TouchTrail.drawHalo`) so it reads on a screen of the accent color. Lighter while hovering,
/// the drag ring's own opacity while pressed. The Mac's system cursor over the mirror is this
/// picture (`MirrorTouchPointer`), and so is each other client's cursor over the mirror, in its
/// color (`RemoteTouchCursorLayer`).
///
/// `shape` takes a circle of diameter 1 to the ring in view points, y down: a scale on the flat
/// mirror, the screen's projection under the point in 3D, so it flattens and leans with it.
public enum TouchPointerPicture {
    /// The ring on a flat screen fitted at `transform`: a scale to the diameter the trail draws
    /// at this zoom, the same wherever the pointer is.
    public static func flatShape(in transform: ScreenCoordinateTransform) -> (CGPoint) -> CGAffineTransform? {
        let fitted = transform.fittedRect
        let diameter = TouchTrail.ringDiameter * TouchTrail.unit(width: fitted.width, height: fitted.height)
        let shape = CGAffineTransform(scaleX: diameter, y: diameter)
        return { _ in shape }
    }

    /// The picture's size, centered on the hot spot: the transformed circle's extents plus room
    /// for the halo.
    public static func size(shape: CGAffineTransform) -> CGSize {
        // Half extents of the transformed circle of radius 1/2, plus room for the halo.
        let padding: CGFloat = 3
        return CGSize(
            width: max(6, ((0.5 * hypot(shape.a, shape.c) + padding) * 2).rounded(.up)),
            height: max(6, ((0.5 * hypot(shape.b, shape.d) + padding) * 2).rounded(.up))
        )
    }

    /// Draws the picture centered in `rect` (y down), in `color`.
    public static func draw(in context: CGContext, rect: CGRect, shape: CGAffineTransform, pressed: Bool, color: CGColor) {
        let linear = CGAffineTransform(a: shape.a, b: shape.b, c: shape.c, d: shape.d, tx: 0, ty: 0)
        let fill = pressed ? 0.3 : 0.15
        let stroke = pressed ? 1 : 0.55
        let dot = pressed ? 1 : 0.8
        // TouchTrail's ring in units of its diameter: a 2/18 stroke inset 1/18.
        let unit = 1 / TouchTrail.ringDiameter
        let disc = CGRect(x: -0.5, y: -0.5, width: 1, height: 1)
        let white = CGColor(gray: 1, alpha: 0.4)
        // The halo keeps its width in view points while the ring flattens.
        var place = linear.concatenating(CGAffineTransform(translationX: rect.midX, y: rect.midY))
        context.saveGState()
        context.setShadow(offset: .zero, blur: 1.5, color: CGColor(gray: 0, alpha: 0.35))
        context.addPath(CGPath(ellipseIn: disc, transform: &place))
        context.setStrokeColor(white)
        context.setLineWidth(0.75)
        context.strokePath()
        context.restoreGState()

        context.saveGState()
        context.translateBy(x: rect.midX, y: rect.midY)
        context.concatenate(linear)
        context.setFillColor(color.copy(alpha: fill) ?? color)
        context.fillEllipse(in: disc)
        context.setStrokeColor(color.copy(alpha: stroke) ?? color)
        context.setLineWidth(2 * unit)
        context.strokeEllipse(in: disc.insetBy(dx: unit, dy: unit))
        context.restoreGState()

        let dotSide: CGFloat = 2.5
        let dotRect = CGRect(x: rect.midX - dotSide / 2, y: rect.midY - dotSide / 2, width: dotSide, height: dotSide)
        context.setFillColor(white)
        context.fillEllipse(in: dotRect.insetBy(dx: -0.5, dy: -0.5))
        context.setFillColor(color.copy(alpha: dot) ?? color)
        context.fillEllipse(in: dotRect)
    }
}

/// The touch pointer's picture as a view, centered where it is placed: another client's cursor
/// over the mirror.
struct TouchPointerCursor: View {
    let shape: CGAffineTransform
    let pressed: Bool
    let color: MirrorPlatformColor

    var body: some View {
        let size = TouchPointerPicture.size(shape: shape)
        Canvas { context, canvasSize in
            context.withCGContext { cg in
                TouchPointerPicture.draw(
                    in: cg,
                    rect: CGRect(origin: .zero, size: canvasSize),
                    shape: shape,
                    pressed: pressed,
                    color: color.cgColor
                )
            }
        }
        .frame(width: size.width, height: size.height)
    }
}
