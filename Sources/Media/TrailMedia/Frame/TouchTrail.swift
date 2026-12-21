import CoreGraphics
import Foundation

/// A touch as Trail shows it over a screen, the same look in the 2D mirror, the 3D mirror and
/// both exports: a trail that thins and fades behind the finger (only its last `lifetime` stays,
/// so its length reads as speed, its tail as direction and its fading as time), the ring under
/// the finger, and a ripple for a tap.
///
/// Points are upright and normalized 0...1; times are seconds on any one clock. Sizes are in
/// screen points, a screen counting `screenLongSidePoints` along its long side (`unit`), so the
/// drawing keeps a finger's size on a phone and on a foldable's nearly square inner panel alike, and
/// looks the same at any resolution.
public struct TouchTrail: Equatable, Sendable {
    public struct Sample: Equatable, Sendable {
        public var point: CGPoint
        public var time: TimeInterval

        public init(point: CGPoint, time: TimeInterval) {
            self.point = point
            self.time = time
        }
    }

    public private(set) var samples: [Sample]
    /// When the finger lifted; nil while it is down.
    public private(set) var liftTime: TimeInterval?
    /// A touch that barely moved: it shows as a ripple, not a trail.
    public private(set) var isTap: Bool

    /// A phone counts about 700 points along its long side (320 across the short one at its
    /// ~0.46 aspect). The long side, not the short one: a foldable's inner panel is nearly
    /// square, and its short side is twice a phone's, which drew the ring twice a finger's size.
    public static let screenLongSidePoints = 700.0

    /// Drawing points per screen unit for a screen `width`×`height` in any unit (pixels, view points).
    public static func unit(width: Double, height: Double) -> Double {
        max(width, height) / screenLongSidePoints
    }
    /// How long a point of the trail stays behind the finger.
    public static let lifetime = 0.3
    public static let ringDiameter = 18.0
    public static let headWidth = 8.0
    /// How long a tap's ripple grows, and how long the ring fades where a swipe lifted.
    public static let rippleSeconds = 0.5
    public static let liftSeconds = 0.25
    /// How long anything shows after the finger lifts.
    public static let tailSeconds = max(lifetime, rippleSeconds, liftSeconds)
    /// The second tap of a double tap, after the first: the mirror and the exports draw both.
    public static let doubleTapGapSeconds = 0.15
    /// A touch that stays within this normalized distance of where it went down is a tap.
    public static let tapDistance = 0.01
    /// Samples closer than this (screen points) to the last kept one are the mouse's tremor.
    static let spacing = 3.0
    /// The trail's curve is cut into pieces about this long (screen points).
    static let step = 1.5

    public init(samples: [Sample] = [], liftTime: TimeInterval? = nil, isTap: Bool = false) {
        self.samples = samples
        self.liftTime = liftTime
        self.isTap = isTap
    }

    public var isEmpty: Bool { samples.isEmpty }

    /// Whether anything still shows at `time`.
    public func isVisible(at time: TimeInterval) -> Bool {
        guard !samples.isEmpty else { return false }
        guard let liftTime else { return true }
        return time - liftTime < Self.tailSeconds
    }

    public mutating func began(at point: CGPoint, time: TimeInterval) {
        samples = [Sample(point: point, time: time)]
        liftTime = nil
        isTap = false
    }

    public mutating func moved(to point: CGPoint, time: TimeInterval) {
        guard !samples.isEmpty, liftTime == nil else { return }
        append(Sample(point: point, time: time))
    }

    public mutating func ended(at point: CGPoint, time: TimeInterval) {
        guard let start = samples.first, liftTime == nil else { return }
        append(Sample(point: point, time: time))
        isTap = samples.allSatisfy { hypot($0.point.x - start.point.x, $0.point.y - start.point.y) < Self.tapDistance }
        liftTime = time
    }

    public mutating func clear() {
        samples = []
        liftTime = nil
        isTap = false
    }

    private mutating func append(_ sample: Sample) {
        if let last = samples.last, last.point == sample.point {
            // A finger held still: the head keeps its time so the tail drains into it.
            samples[samples.count - 1].time = sample.time
            return
        }
        samples.append(sample)
        // Only what can still show (the down point stays for the tap test while it is short).
        let cutoff = sample.time - Self.lifetime - 0.1
        if let first = samples.firstIndex(where: { $0.time >= cutoff }), first > 1 {
            samples.removeFirst(first - 1)
        }
    }

    // MARK: Drawing

    /// Draws the touch as it is at `time` into `context`. `place` maps an upright normalized
    /// point to the context's user space (the screen's rotation and size): the trail is drawn
    /// upright through it, so it turns with the screen. `reduceMotion` keeps the tap's ripple
    /// from growing. `drawsRing` false leaves out the ring under the finger, for a surface whose
    /// pointer is that ring (the live 2D mirror); captures always draw it.
    public func draw(
        in context: CGContext,
        at time: TimeInterval,
        color: CGColor,
        reduceMotion: Bool = false,
        drawsRing: Bool = true,
        place: (CGPoint) -> CGPoint
    ) {
        guard let head = samples.last else { return }
        let origin = place(.zero)
        let alongX = place(CGPoint(x: 1, y: 0))
        let alongY = place(CGPoint(x: 0, y: 1))
        let width = hypot(alongX.x - origin.x, alongX.y - origin.y)
        let height = hypot(alongY.x - origin.x, alongY.y - origin.y)
        guard width > 0, height > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        // Upright pixels (y down) to the context: rotation and scale only, so circles stay round.
        context.concatenate(CGAffineTransform(
            a: (alongX.x - origin.x) / width, b: (alongX.y - origin.y) / width,
            c: (alongY.x - origin.x) / height, d: (alongY.y - origin.y) / height,
            tx: origin.x, ty: origin.y
        ))
        let size = CGSize(width: width, height: height)
        let unit = Self.unit(width: width, height: height)
        func paint(_ alpha: Double) -> CGColor { color.copy(alpha: color.alpha * alpha) ?? color }
        let headPoint = CGPoint(x: head.point.x * width, y: head.point.y * height)
        let lifted = liftTime.map { time - $0 }

        if isTap, let lifted {
            guard lifted <= Self.rippleSeconds else { return }
            let progress = min(1, max(0, lifted / Self.rippleSeconds))
            let eased = 1 - pow(1 - progress, 3)
            let d = 22 * (reduceMotion ? 1 : 0.7 + 1.8 * eased) * unit
            let ripple = CGRect(x: headPoint.x - d / 2, y: headPoint.y - d / 2, width: d, height: d)
            Self.drawHalo(in: context, outside: ripple.insetBy(dx: -1.25 * unit, dy: -1.25 * unit), unit: unit, alpha: 1 - eased)
            context.setStrokeColor(paint(0.95 * (1 - eased)))
            context.setLineWidth(2.5 * unit)
            context.strokeEllipse(in: ripple)
            return
        }

        drawRibbon(in: context, size: size, unit: unit, at: time, paint: paint)

        guard drawsRing else { return }
        let ringAlpha = lifted.map { max(0, 1 - $0 / Self.liftSeconds) } ?? 1
        guard ringAlpha > 0 else { return }
        let d = Self.ringDiameter * unit
        let rect = CGRect(x: headPoint.x - d / 2, y: headPoint.y - d / 2, width: d, height: d)
        Self.drawHalo(in: context, outside: rect, unit: unit, alpha: ringAlpha)
        context.setFillColor(paint(0.3 * ringAlpha))
        context.fillEllipse(in: rect)
        context.setStrokeColor(paint(ringAlpha))
        context.setLineWidth(2 * unit)
        context.strokeEllipse(in: rect.insetBy(dx: unit, dy: unit))
    }

    /// A white hairline just outside a ring's edge over a soft shadow, as the system cursors and
    /// the mirror's pointer have (`MirrorTouchPointer`): the accent ring still reads on a screen
    /// of the same color, and stays quiet everywhere else.
    static func drawHalo(in context: CGContext, outside edge: CGRect, unit: Double, alpha: Double) {
        guard alpha > 0 else { return }
        let width = 0.75 * unit
        context.saveGState()
        context.setShadow(offset: .zero, blur: 1.5 * unit, color: CGColor(gray: 0, alpha: 0.35 * alpha))
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.4 * alpha))
        context.setLineWidth(width)
        context.strokeEllipse(in: edge.insetBy(dx: -width / 2, dy: -width / 2))
        context.restoreGState()
    }

    /// A ribbon from the head back to where the lifetime runs out: wide and solid at the finger,
    /// down to a point at the tail like a long triangle (narrowing with age and along its length), with a round cap at the head. Its quads go into a few opacity
    /// bands, one path and one fill each: a handful of draws, and no seam between quads.
    private func drawRibbon(
        in context: CGContext,
        size: CGSize,
        unit: Double,
        at time: TimeInterval,
        paint: (Double) -> CGColor
    ) {
        let pixels = samples.map {
            Sample(point: CGPoint(x: $0.point.x * size.width, y: $0.point.y * size.height), time: $0.time)
        }
        let curve = Self.smoothed(pixels, spacing: Self.spacing * unit, step: Self.step * unit)
        guard curve.count > 1 else { return }
        // How far along the ribbon each point lies, from the tail (0) to the finger (1): the
        // width tapers with it as well as with age, so the tail always ends in a point, even
        // before its oldest point has aged (the first moments of a drag).
        var along = [0.0]
        for index in 1 ..< curve.count {
            let a = curve[index - 1].point, b = curve[index].point
            along.append(along[index - 1] + hypot(b.x - a.x, b.y - a.y))
        }
        let length = max(0.0001, along[along.count - 1])

        func edges(_ index: Int) -> (left: CGPoint, right: CGPoint, strength: Double) {
            let p = curve[index].point
            let a = curve[max(0, index - 1)].point
            let b = curve[min(curve.count - 1, index + 1)].point
            var dx = b.x - a.x, dy = b.y - a.y
            let length = max(0.0001, hypot(dx, dy))
            dx /= length
            dy /= length
            let age = max(0, min(1, 1 - (time - curve[index].time) / Self.lifetime))
            let strength = min(age, along[index] / length)
            let half = Self.headWidth * unit * strength / 2
            return (CGPoint(x: p.x - dy * half, y: p.y + dx * half), CGPoint(x: p.x + dy * half, y: p.y - dx * half), strength)
        }
        // The width carries the age; the opacity only softens it.
        func alpha(_ strength: Double) -> Double { 0.9 * strength.squareRoot() }

        let bands = 16
        let paths = (0 ..< bands).map { _ in CGMutablePath() }
        var previous = edges(0)
        for index in 1 ..< curve.count {
            let next = edges(index)
            let strength = (previous.strength + next.strength) / 2
            if strength > 0.001 {
                let band = min(bands - 1, Int(strength * Double(bands)))
                paths[band].addLines(between: [previous.left, next.left, next.right, previous.right])
                paths[band].closeSubpath()
            }
            previous = next
        }
        for band in 0 ..< bands where !paths[band].isEmpty {
            context.setFillColor(paint(alpha((Double(band) + 0.5) / Double(bands))))
            context.addPath(paths[band])
            context.fillPath()
        }

        // The round cap: only the half past the last edge, so it does not darken the ribbon.
        let head = curve[curve.count - 1].point
        let back = curve[curve.count - 2].point
        let radius = hypot(previous.left.x - head.x, previous.left.y - head.y)
        guard previous.strength > 0.001, radius > 0.01 else { return }
        let forward = atan2(head.y - back.y, head.x - back.x)
        let cap = CGMutablePath()
        cap.addLines(between: (0 ... 16).map { step in
            let angle = forward + .pi / 2 - .pi * Double(step) / 16
            return CGPoint(x: head.x + radius * cos(angle), y: head.y + radius * sin(angle))
        })
        cap.closeSubpath()
        context.setFillColor(paint(alpha(previous.strength)))
        context.addPath(cap)
        context.fillPath()
    }

    // MARK: Smoothing

    /// The samples as one smooth curve, time interpolated with the position: the tremor dropped
    /// and averaged out (the ends stay, so the head is still under the finger), corners cut,
    /// then a centripetal Catmull-Rom (no loops or cusps where samples bunch up) cut into pieces
    /// about `step` long, so a fast stretch is as round as a slow one.
    static func smoothed(_ samples: [Sample], spacing: Double, step: Double) -> [Sample] {
        guard samples.count > 2 else { return samples }
        let points = chaikin(averaged(spaced(samples, spacing: spacing)))
        var out: [Sample] = [points[0]]
        for i in 0 ..< points.count - 1 {
            let s0 = points[max(0, i - 1)], s1 = points[i], s2 = points[i + 1]
            let s3 = points[min(points.count - 1, i + 2)]
            let length = hypot(s2.point.x - s1.point.x, s2.point.y - s1.point.y)
            let pieces = max(1, Int((length / step).rounded(.up)))
            for piece in 1 ... pieces {
                let u = Double(piece) / Double(pieces)
                out.append(Sample(
                    point: centripetal(s0.point, s1.point, s2.point, s3.point, u),
                    time: s1.time + (s2.time - s1.time) * u
                ))
            }
        }
        return out
    }

    /// Drops samples closer than `spacing` to the last kept one; the last always stays.
    private static func spaced(_ samples: [Sample], spacing: Double) -> [Sample] {
        guard samples.count > 2 else { return samples }
        var out: [Sample] = [samples[0]]
        for sample in samples.dropFirst().dropLast() {
            let last = out[out.count - 1].point
            if hypot(sample.point.x - last.x, sample.point.y - last.y) >= spacing { out.append(sample) }
        }
        let head = samples[samples.count - 1]
        let last = out[out.count - 1].point
        if out.count > 1, hypot(head.point.x - last.x, head.point.y - last.y) < spacing / 2 {
            out[out.count - 1] = head
        } else {
            out.append(head)
        }
        return out
    }

    /// A Gaussian average over the neighbours on each side, the window shrinking toward the ends
    /// so it stays symmetric: the first and last sample keep their place.
    private static func averaged(_ samples: [Sample], reach: Int = 4) -> [Sample] {
        guard samples.count > 2 else { return samples }
        let sigma = Double(reach) / 2
        return samples.indices.map { i in
            let k = min(reach, i, samples.count - 1 - i)
            var x = 0.0, y = 0.0, total = 0.0
            for j in -k ... k {
                let w = exp(-Double(j * j) / (2 * sigma * sigma))
                x += samples[i + j].point.x * w
                y += samples[i + j].point.y * w
                total += w
            }
            return Sample(point: CGPoint(x: x / total, y: y / total), time: samples[i].time)
        }
    }

    /// Chaikin corner cutting, keeping the first and last sample.
    private static func chaikin(_ samples: [Sample]) -> [Sample] {
        guard samples.count > 2 else { return samples }
        var out: [Sample] = [samples[0]]
        for i in 0 ..< samples.count - 1 {
            let a = samples[i], b = samples[i + 1]
            func mix(_ f: Double) -> Sample {
                Sample(
                    point: CGPoint(x: a.point.x + (b.point.x - a.point.x) * f, y: a.point.y + (b.point.y - a.point.y) * f),
                    time: a.time + (b.time - a.time) * f
                )
            }
            if i > 0 { out.append(mix(0.25)) }
            if i < samples.count - 2 { out.append(mix(0.75)) }
        }
        out.append(samples[samples.count - 1])
        return out
    }

    /// Centripetal Catmull-Rom (Barry-Goldman) between p1 and p2 at `u` in 0...1.
    private static func centripetal(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, _ u: Double) -> CGPoint {
        func knot(_ a: CGPoint, _ b: CGPoint) -> Double { max(1e-4, hypot(b.x - a.x, b.y - a.y).squareRoot()) }
        func lerp(_ a: CGPoint, _ b: CGPoint, _ ta: Double, _ tb: Double, _ t: Double) -> CGPoint {
            let f = (t - ta) / (tb - ta)
            return CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
        }
        let t1 = knot(p0, p1)
        let t2 = t1 + knot(p1, p2)
        let t3 = t2 + knot(p2, p3)
        let t = t1 + (t2 - t1) * u
        let a1 = lerp(p0, p1, 0, t1, t), a2 = lerp(p1, p2, t1, t2, t), a3 = lerp(p2, p3, t2, t3, t)
        let b1 = lerp(a1, a2, 0, t2, t), b2 = lerp(a2, a3, t1, t3, t)
        return lerp(b1, b2, t1, t2, t)
    }
}

extension TouchTrail {
    /// A point of a touch's whole path, known before it is drawn: where the finger was
    /// `seconds` after it went down.
    public struct PathPoint: Equatable, Sendable {
        public var point: CGPoint
        public var seconds: TimeInterval

        public init(point: CGPoint, seconds: TimeInterval) {
            self.point = point
            self.seconds = seconds
        }
    }

    /// From the finger going down to it lifting: the declared duration, or the last point's time
    /// when the path runs longer.
    public static func length(of path: [PathPoint], duration: TimeInterval) -> TimeInterval {
        max(duration, path.last?.seconds ?? 0)
    }

    /// Where the finger was `elapsed` seconds after it went down, between the path's points.
    public static func point(of path: [PathPoint], at elapsed: TimeInterval) -> CGPoint? {
        guard let first = path.first else { return nil }
        guard let next = path.firstIndex(where: { $0.seconds > elapsed }) else { return path[path.count - 1].point }
        guard next > 0 else { return first.point }
        let a = path[next - 1], b = path[next]
        let f = (elapsed - a.seconds) / (b.seconds - a.seconds)
        return CGPoint(x: a.point.x + (b.point.x - a.point.x) * f, y: a.point.y + (b.point.y - a.point.y) * f)
    }

    /// A touch whose whole path is known (an action from the CLI or MCP, a recorded one) as it
    /// shows `elapsed` seconds after the finger went down, on a clock that starts at 0 then: the
    /// trail behind the finger up to `elapsed`, then the lift. The live mirrors and the exports
    /// rebuild the same drawing from it. Empty for an empty path.
    public static func replaying(_ path: [PathPoint], duration: TimeInterval, at elapsed: TimeInterval) -> TouchTrail {
        var trail = TouchTrail()
        guard let first = path.first else { return trail }
        trail.began(at: first.point, time: 0)
        for recorded in path.dropFirst() {
            guard recorded.seconds <= elapsed else { break }
            trail.moved(to: recorded.point, time: recorded.seconds)
        }
        let length = length(of: path, duration: duration)
        if elapsed < length {
            // The finger between two points of the path.
            if let point = point(of: path, at: elapsed) { trail.moved(to: point, time: elapsed) }
        } else {
            trail.ended(at: path[path.count - 1].point, time: length)
        }
        return trail
    }
}
