import CoreGraphics
import Foundation

extension TouchTrail {
    /// Draws the touch into a CoreGraphics context (`draw(on:)` with `CoreGraphicsTouchCanvas`).
    public func draw(
        in context: CGContext,
        at time: TimeInterval,
        color: CGColor,
        reduceMotion: Bool = false,
        drawsRing: Bool = true,
        place: (CGPoint) -> CGPoint
    ) {
        draw(
            on: CoreGraphicsTouchCanvas(context: context),
            at: time,
            color: color,
            reduceMotion: reduceMotion,
            drawsRing: drawsRing,
            place: place
        )
    }
}

/// A touch drawn into a `CGContext`: the mirror's overlays, the exports and the 3D screen texture.
struct CoreGraphicsTouchCanvas: TouchCanvas {
    let context: CGContext

    func color(_ base: CGColor, alpha: Double) -> CGColor {
        base.copy(alpha: base.alpha * alpha) ?? base
    }

    func gray(_ white: Double, alpha: Double) -> CGColor {
        CGColor(gray: white, alpha: alpha)
    }

    func saveState() {
        context.saveGState()
    }

    func restoreState() {
        context.restoreGState()
    }

    func concatenate(a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double) {
        context.concatenate(CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty))
    }

    func fillEllipse(in rect: CGRect, color: CGColor) {
        context.setFillColor(color)
        context.fillEllipse(in: rect)
    }

    func strokeEllipse(in rect: CGRect, color: CGColor, lineWidth: Double) {
        context.setStrokeColor(color)
        context.setLineWidth(lineWidth)
        context.strokeEllipse(in: rect)
    }

    func strokeEllipse(in rect: CGRect, color: CGColor, lineWidth: Double, shadowBlur: Double, shadowColor: CGColor) {
        context.saveGState()
        context.setShadow(offset: .zero, blur: shadowBlur, color: shadowColor)
        strokeEllipse(in: rect, color: color, lineWidth: lineWidth)
        context.restoreGState()
    }

    func fillPolygons(_ polygons: [[CGPoint]], color: CGColor) {
        let path = CGMutablePath()
        for polygon in polygons {
            path.addLines(between: polygon)
            path.closeSubpath()
        }
        context.setFillColor(color)
        context.addPath(path)
        context.fillPath()
    }
}
