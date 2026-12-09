import SwiftUI

/// The driver's shape, by arrival slot (who is who without telling colors apart): circle, square,
/// triangle, drop, hexagon, star. Used by the presence pill and the touch's name tag.
/// Corners are rounded in the path itself, so fill and stroke round together. Same as the mock's.
public struct PresenceShape: Shape {
    let kind: Int

    public init(kind: Int) {
        self.kind = kind
    }

    /// Every shape spans the box's full height (rounded corners pull a vertex in, so the drawn
    /// path is measured and scaled back to the box), centered across.
    public func path(in rect: CGRect) -> Path {
        let raw = rawPath(in: rect)
        let bounds = raw.boundingRect
        guard bounds.height > 0 else { return raw }
        let scale = rect.height / bounds.height
        return raw
            .applying(CGAffineTransform(translationX: -bounds.midX, y: -bounds.midY))
            .applying(CGAffineTransform(scaleX: scale, y: scale))
            .applying(CGAffineTransform(translationX: rect.midX, y: rect.midY))
    }

    private func rawPath(in rect: CGRect) -> Path {
        let corner = rect.width * 0.14
        switch kind % 6 {
        case 0:
            return Circle().path(in: rect)
        case 1:
            return RoundedRectangle(cornerRadius: rect.width * 0.22, style: .continuous).path(in: rect)
        case 2:
            return Self.rounded([
                CGPoint(x: rect.midX, y: rect.minY),
                CGPoint(x: rect.maxX, y: rect.maxY),
                CGPoint(x: rect.minX, y: rect.maxY),
            ], radius: corner)
        case 3:
            // A drop: round at the bottom, coming to a soft point at the top.
            let radius = rect.width * 0.42
            let center = CGPoint(x: rect.midX, y: rect.maxY - radius)
            let top = CGPoint(x: rect.midX, y: rect.minY)
            return Path { p in
                p.move(to: top)
                p.addQuadCurve(to: CGPoint(x: center.x + radius, y: center.y),
                               control: CGPoint(x: center.x + radius, y: rect.minY + rect.height * 0.38))
                p.addArc(center: center, radius: radius, startAngle: .degrees(0), endAngle: .degrees(180), clockwise: false)
                p.addQuadCurve(to: top,
                               control: CGPoint(x: center.x - radius, y: rect.minY + rect.height * 0.38))
                p.closeSubpath()
            }
        case 4:
            return Self.rounded(Self.polygon(in: rect, points: 6, inner: nil), radius: corner)
        default:
            return Self.rounded(Self.polygon(in: rect, points: 5, inner: 0.45), radius: corner * 0.6)
        }
    }

    /// A closed polygon with every vertex rounded by an arc tangent to both edges.
    static func rounded(_ points: [CGPoint], radius: CGFloat) -> Path {
        Path { p in
            guard points.count > 2 else { return }
            let first = points[0], last = points[points.count - 1]
            // Start halfway along the last edge, so every vertex gets its arc.
            p.move(to: CGPoint(x: (last.x + first.x) / 2, y: (last.y + first.y) / 2))
            for i in points.indices {
                p.addArc(tangent1End: points[i], tangent2End: points[(i + 1) % points.count], radius: radius)
            }
            p.closeSubpath()
        }
    }

    /// The vertices of a regular polygon, or a star when `inner` (inner radius ratio) is given.
    static func polygon(in rect: CGRect, points: Int, inner: CGFloat?) -> [CGPoint] {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let count = inner == nil ? points : points * 2
        return (0 ..< count).map { i in
            let angle = -CGFloat.pi / 2 + CGFloat(i) * 2 * .pi / CGFloat(count)
            let r = inner.map { i.isMultiple(of: 2) ? radius : radius * $0 } ?? radius
            return CGPoint(x: center.x + cos(angle) * r, y: center.y + sin(angle) * r)
        }
    }
}
