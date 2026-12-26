// Generates every platform's icons from the drawings in Design/Icons:
//
//   swift scripts/generate-icons.swift
//
//   Design/Icons/<name>.svg                      the drawing, the only file to edit (see Design/Icons/README.md)
//   Design/Icons/Generated/Apple                 SF Symbols, `trail.<name>`, in layers and in every weight, and the
//                                               TrailIcons module that carries them
//   Design/Icons/Generated/Android/drawable      VectorDrawables, `trail_<name>`, one color; devices also in two parts
//   Design/Icons/Generated/Web/trail-icons.svg   one sprite, colored through CSS variables
//   Design/Icons/Generated/manifest.json         hashes that scripts/test_icons.py checks on any system
//
// An SF Symbol weight interpolates only between masters whose layers have the same points, so the symbols never use
// a boolean operation: strokes become outlines with a fixed number of points, and whatever a layer hides is erased by
// the symbol itself (`-sfsymbols-clear-behind`). Android and the web have no such layer, so their shapes are cut here.
import AppKit
import CryptoKit

typealias P = CGPoint

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("generate-icons: \(message)\n".utf8))
    exit(1)
}

// MARK: - Geometry

enum Segment {
    case line(P, P)
    case curve(P, P, P, P)

    var start: P { switch self { case let .line(a, _), let .curve(a, _, _, _): a } }
    var end: P { switch self { case let .line(_, b), let .curve(_, _, _, b): b } }
    var reversed: Segment {
        switch self {
        case let .line(a, b): .line(b, a)
        case let .curve(a, b, c, d): .curve(d, c, b, a)
        }
    }

    var length: CGFloat {
        guard case let .curve(a, b, c, d) = self else { return hypot(end.x - start.x, end.y - start.y) }
        var last = a, sum: CGFloat = 0
        for i in 1...16 {
            let t = CGFloat(i) / 16, u = 1 - t
            let p = P(x: u * u * u * a.x + 3 * u * u * t * b.x + 3 * u * t * t * c.x + t * t * t * d.x,
                      y: u * u * u * a.y + 3 * u * u * t * b.y + 3 * u * t * t * c.y + t * t * t * d.y)
            sum += hypot(p.x - last.x, p.y - last.y)
            last = p
        }
        return sum
    }

    /// Unit tangents at both ends.
    var tangents: (P, P) {
        func unit(_ candidates: [(P, P)]) -> P {
            for (a, b) in candidates {
                let length = hypot(b.x - a.x, b.y - a.y)
                if length > 1e-6 { return P(x: (b.x - a.x) / length, y: (b.y - a.y) / length) }
            }
            return P(x: 1, y: 0)
        }
        switch self {
        case let .line(a, b): let t = unit([(a, b)]); return (t, t)
        case let .curve(a, b, c, d): return (unit([(a, b), (a, c), (a, d)]), unit([(c, d), (b, d), (a, d)]))
        }
    }

    /// Pieces that turn at most about a right angle, all to the same side: what one offset curve can follow.
    var pieces: [Segment] {
        guard case let .curve(a, b, c, d) = self else { return [self] }
        let (t0, t1) = tangents
        let chord = P(x: d.x - a.x, y: d.y - a.y)
        let s0 = cross(t0, chord), s1 = cross(chord, t1)
        let small = hypot(chord.x, chord.y) * 0.02
        let inflects = s0 * s1 < 0 && abs(s0) > small && abs(s1) > small
        guard abs(turn(t0, t1)) > 1.75 || inflects else { return [self] }
        func mid(_ p: P, _ q: P) -> P { P(x: (p.x + q.x) / 2, y: (p.y + q.y) / 2) }
        let ab = mid(a, b), bc = mid(b, c), cd = mid(c, d), abc = mid(ab, bc), bcd = mid(bc, cd), m = mid(abc, bcd)
        return Segment.curve(a, ab, abc, m).pieces + Segment.curve(m, bcd, cd, d).pieces
    }
}

func cross(_ a: P, _ b: P) -> CGFloat { a.x * b.y - a.y * b.x }
func turn(_ a: P, _ b: P) -> CGFloat { atan2(cross(a, b), a.x * b.x + a.y * b.y) }

/// A point the system passes through when it draws a stroke: where the pen is on each side of the outline, as the
/// outline's index plus the distance along it, from 0 to 1.
struct Guide {
    var kind: Int
    var progress, left, right: CGFloat

    /// The same point once both outlines run the other way.
    var flipped: Guide {
        func flip(_ x: CGFloat) -> CGFloat { x.rounded(.down) * 2 + 1 - x }
        return Guide(kind: kind, progress: progress, left: flip(left), right: flip(right))
    }
}

struct Subpath {
    var segments: [Segment]
    var closed: Bool

    var reversed: Subpath { Subpath(segments: segments.reversed().map(\.reversed), closed: closed) }

    /// Signed area, exact for lines and cubic curves.
    var area: CGFloat {
        var sum: CGFloat = 0
        for segment in segments {
            switch segment {
            case let .line(a, b): sum += cross(a, b) / 2
            case let .curve(a, b, c, d):
                sum += (6 * cross(a, b) + 3 * cross(a, c) + cross(a, d) + 3 * cross(b, c) + 3 * cross(b, d) + 6 * cross(c, d)) / 20
            }
        }
        if let first = segments.first, let last = segments.last { sum += cross(last.end, first.start) / 2 }
        return sum
    }
}

typealias Outline = [Subpath]

func cgPath(_ outline: Outline) -> CGPath {
    let path = CGMutablePath()
    for subpath in outline {
        guard let first = subpath.segments.first else { continue }
        path.move(to: first.start)
        for segment in subpath.segments {
            switch segment {
            case let .line(_, b): path.addLine(to: b)
            case let .curve(_, b, c, d): path.addCurve(to: d, control1: b, control2: c)
            }
        }
        if subpath.closed { path.closeSubpath() }
    }
    return path
}

/// Reads absolute M, L, C and Z, the only commands the drawings use.
func outline(_ d: String, file: String) -> Outline {
    var result: Outline = [], current = P.zero, start = P.zero
    let scanner = Scanner(string: d)
    func point() -> P {
        guard let x = scanner.scanDouble() else { fail("\(file): bad number in a path") }
        _ = scanner.scanString(",")
        guard let y = scanner.scanDouble() else { fail("\(file): bad number in a path") }
        return P(x: x, y: y)
    }
    func add(_ segment: Segment) {
        if result.isEmpty { fail("\(file): a path must start with M") }
        result[result.count - 1].segments.append(segment)
        current = segment.end
    }
    while !scanner.isAtEnd {
        switch scanner.scanCharacter() {
        case "M": start = point(); current = start; result.append(Subpath(segments: [], closed: false))
        case "L": add(.line(current, point()))
        case "C": let a = point(), b = point(), c = point(); add(.curve(current, a, b, c))
        case "Z":
            if result.isEmpty { fail("\(file): a path must start with M") }
            result[result.count - 1].closed = true
            current = start
        case let command: fail("\(file): use only absolute M, L, C and Z (found \(command.map(String.init) ?? "nothing"))")
        }
    }
    return result
}

/// The same drawing with every point moved from `a` towards `b`, past it when `amount` is over 1.
func mix(_ a: Outline, _ b: Outline, _ amount: CGFloat, file: String) -> Outline {
    func m(_ p: P, _ q: P) -> P { P(x: p.x + (q.x - p.x) * amount, y: p.y + (q.y - p.y) * amount) }
    guard a.count == b.count else { fail("\(file): its weights have different points") }
    return zip(a, b).map { s, t in
        guard s.segments.count == t.segments.count else { fail("\(file): its weights have different points") }
        return Subpath(segments: zip(s.segments, t.segments).map { x, y in
            switch (x, y) {
            case let (.line(a0, a1), .line(b0, b1)): .line(m(a0, b0), m(a1, b1))
            case let (.curve(a0, a1, a2, a3), .curve(b0, b1, b2, b3)): .curve(m(a0, b0), m(a1, b1), m(a2, b2), m(a3, b3))
            default: fail("\(file): its weights have different points")
            }
        }, closed: s.closed)
    }
}

/// The outline of a round stroke, and the guides to draw it on. Its points depend only on the path, never on the width.
func stroke(_ path: Outline, width: CGFloat) -> (outline: Outline, guides: [Guide]) {
    let h = width / 2
    func normal(_ t: P) -> P { P(x: t.y * h, y: -t.x * h) }
    func offset(_ p: P, _ t: P) -> P { let n = normal(t); return P(x: p.x + n.x, y: p.y + n.y) }

    /// Arc around `center` that starts at the offset of tangent `t` and turns by `angle`.
    func arc(_ center: P, _ t: P, _ angle: CGFloat) -> [Segment] {
        let steps = max(1, Int((abs(angle) / (.pi / 2) - 1e-3).rounded(.up)))
        let step = angle / CGFloat(steps), handle = 4 / 3 * tan(step / 4)
        var from = normal(t), out: [Segment] = []
        for _ in 0..<steps {
            let to = P(x: from.x * cos(step) - from.y * sin(step), y: from.x * sin(step) + from.y * cos(step))
            out.append(.curve(
                P(x: center.x + from.x, y: center.y + from.y),
                P(x: center.x + from.x - from.y * handle, y: center.y + from.y + from.x * handle),
                P(x: center.x + to.x + to.y * handle, y: center.y + to.y - to.x * handle),
                P(x: center.x + to.x, y: center.y + to.y)))
            from = to
        }
        return out
    }

    /// One side of the path, joins included, and the distance along it to the middle and the end of every segment.
    func side(_ segments: [Segment], closed: Bool) -> (out: [Segment], middles: [CGFloat], ends: [CGFloat]) {
        var out: [Segment] = [], middles: [CGFloat] = [], ends: [CGFloat] = []
        func length() -> CGFloat { out.reduce(0) { $0 + $1.length } }
        for (i, segment) in segments.enumerated() {
            let (t0, t1) = segment.tangents
            let a = offset(segment.start, t0), b = offset(segment.end, t1)
            switch segment {
            case .line: out.append(.line(a, b))
            case let .curve(p0, p1, p2, p3):
                let dx = p3.x - p0.x, dy = p3.y - p0.y
                let k = ((b.x - a.x) * dx + (b.y - a.y) * dy) / (dx * dx + dy * dy)
                out.append(.curve(a, P(x: a.x + (p1.x - p0.x) * k, y: a.y + (p1.y - p0.y) * k),
                                  P(x: b.x + (p2.x - p3.x) * k, y: b.y + (p2.y - p3.y) * k), b))
            }
            let end = length()
            middles.append(end - out[out.count - 1].length / 2)
            ends.append(end)
            guard i + 1 < segments.count || closed else { continue }
            let next = segments[(i + 1) % segments.count].tangents.0, angle = turn(t1, next)
            if abs(angle) < 0.02 { continue }
            let vertex = segment.end
            if angle > 0 { out += arc(vertex, t1, angle) } else {
                out += [.line(b, vertex), .line(vertex, offset(vertex, next))]
            }
            ends[i] = (end + length()) / 2
        }
        return (out, middles, ends)
    }

    var outline: Outline = [], guides: [Guide] = []
    for subpath in path {
        var segments = subpath.segments
        if subpath.closed, let a = segments.last?.end, let b = segments.first?.start { segments.append(.line(a, b)) }
        segments = segments.filter { hypot($0.end.x - $0.start.x, $0.end.y - $0.start.y) > 1e-4 }.flatMap(\.pieces)
        if subpath.closed, let top = segments.indices.min(by: { segments[$0].start.y < segments[$1].start.y - 1e-6 }) {
            segments = Array(segments[top...] + segments[..<top])  // a closed stroke is drawn from its top
        }
        // The system twists a closed stroke that turns both ways or is very small while it draws it: such a stroke is
        // drawn open, ending where it starts, and looks the same.
        let turns = segments.indices.map { turn(segments[$0].tangents.1, segments[($0 + 1) % segments.count].tangents.0) }
            + segments.map { turn($0.tangents.0, $0.tangents.1) }
        let size = cgPath([subpath]).boundingBoxOfPath
        let closed = subpath.closed && !(turns.contains { $0 > 0.05 } && turns.contains { $0 < -0.05 }) && max(size.width, size.height) > 6
        guard let first = segments.first, let last = segments.last else { continue }
        let back = segments.reversed().map(\.reversed), count = segments.count
        let left = side(segments, closed: closed), right = side(back, closed: closed)
        let index = CGFloat(outline.count)
        var leftTotal = left.out.reduce(0) { $0 + $1.length }, rightStart: CGFloat = 0, rightTotal = right.out.reduce(0) { $0 + $1.length }
        var leftSeam: CGFloat = 0, rightSeam: CGFloat = 0
        if closed {
            // The outlines start halfway: the system bends a stroke whose first guide is where its outline starts.
            func opened(_ side: [Segment]) -> (Subpath, CGFloat) {
                let half = side.count / 2
                return (Subpath(segments: Array(side[half...] + side[..<half]), closed: true), side[..<half].reduce(0) { $0 + $1.length })
            }
            let (outer, outerSeam) = opened(left.out), (inside, insideSeam) = opened(right.out)
            outline += [outer, inside]
            (leftSeam, rightSeam) = (outerSeam, insideSeam)
        } else {
            let caps = [arc(last.end, last.tangents.1, .pi), arc(first.start, back[count - 1].tangents.1, .pi)]
            let cap = caps[0].reduce(0) { $0 + $1.length }
            outline.append(Subpath(segments: left.out + caps[0] + right.out + caps[1], closed: true))
            rightStart = leftTotal + cap
            leftTotal += rightTotal + 2 * cap
            rightTotal = leftTotal
        }
        // An outline's end is also the next one's start: stay just inside it.
        func place(_ distance: CGFloat, _ total: CGFloat, _ outline: CGFloat) -> CGFloat { outline + min(max(distance / total, 0.0005), 0.9995) }
        let whole = segments.reduce(0) { $0 + $1.length }, inner = closed ? index + 1 : index
        let rightEnd = right.ends[count - 1]
        func guide(_ kind: Int, _ progress: CGFloat, _ l: CGFloat, _ r: CGFloat) -> Guide {
            func along(_ distance: CGFloat, _ seam: CGFloat, _ total: CGFloat) -> CGFloat { distance < seam ? distance - seam + total : distance - seam }
            return Guide(kind: kind, progress: progress, left: place(along(l, leftSeam, leftTotal), leftTotal, index),
                         right: place(along(rightStart + r, rightSeam, rightTotal), rightTotal, inner))
        }
        let start = guide(closed ? 4 : 0, 0, 0, closed ? 0 : rightEnd)
        guides.append(start)
        var walked: CGFloat = 0
        for (i, segment) in segments.enumerated() {
            if case .curve = segment { guides.append(guide(0, (walked + segment.length / 2) / whole, left.middles[i], right.middles[count - 1 - i])) }
            walked += segment.length
            if i + 1 < count { guides.append(guide(0, walked / whole, left.ends[i], right.ends[count - 2 - i])) }
        }
        guides.append(closed ? Guide(kind: 0, progress: 1, left: start.left, right: start.right) : guide(0, 1, left.ends[count - 1], 0))
    }
    return (outline, guides)
}

/// Every filled region winds the same way, so overlapping shapes of one layer add up under the nonzero rule.
func oriented(_ path: Outline) -> Outline { path.reduce(0) { $0 + $1.area } < 0 ? path.map(\.reversed) : path }

/// An even-odd drawing with the winding that gives the same result under the nonzero rule.
func nonzero(_ path: Outline) -> Outline {
    path.enumerated().map { i, subpath in
        let probe = subpath.segments[0].start
        let depth = path.enumerated().filter { $0.offset != i && cgPath([$0.element]).contains(probe) }.count
        return (subpath.area > 0) == depth.isMultiple(of: 2) ? subpath : subpath.reversed
    }
}

func scaled(_ path: Outline, by k: CGFloat, from center: P? = nil) -> Outline {
    let box = cgPath(path).boundingBoxOfPath, center = center ?? P(x: box.midX, y: box.midY)
    func s(_ p: P) -> P { P(x: center.x + (p.x - center.x) * k, y: center.y + (p.y - center.y) * k) }
    return path.map { Subpath(segments: $0.segments.map { segment in
        switch segment {
        case let .line(a, b): .line(s(a), s(b))
        case let .curve(a, b, c, d): .curve(s(a), s(b), s(c), s(d))
        }
    }, closed: $0.closed) }
}

// MARK: - Drawings

/// Stroke width of a regular line on the 20 × 20 grid. Gaps around a cut are measured from it.
let line: CGFloat = 1.55

enum Role: String { case line, solid, screen, cut }

struct Layer {
    var role: Role
    var level: Int
    var color: String
    var path: Outline
    /// Stroke width at the regular weight; 0 for a plain fill.
    var width: CGFloat
    var filled: Bool
    var evenOdd: Bool
    var part: String?
    /// The name of the shape of an enclosure. Icons with the same one keep it still when one replaces the other.
    var shape: String?
    /// From which signal or volume on, 0 to 1, a symbol with a variable value shows this layer.
    var value: String?
}

struct Drawing {
    var name: String
    /// A device that the lists show on a disc, where its outline and its screen take separate colors.
    var disc: Bool
    /// The icon this one is a state of. The system keeps what both share in place when one replaces the other.
    var base: String?
    /// The SF Symbol for the same idea. Apple platforms and Android use the system's own icon, so only the web gets this one.
    var system: String?
    /// False for an icon the system shrinks and grows back when it replaces another, instead of drawing its strokes.
    var draws: Bool
    /// How much larger than the grid the icon is drawn, with the same stroke.
    var size: CGFloat
    var regular: [Layer]
    var thin: [Layer]?
    var black: [Layer]?

    /// The drawing at that size, still centered on the grid.
    var grown: Drawing {
        func grow(_ layers: [Layer]) -> [Layer] {
            layers.map { layer in
                var layer = layer
                layer.path = scaled(layer.path, by: size, from: P(x: 10, y: 10))
                return layer
            }
        }
        var drawing = self
        (drawing.regular, drawing.thin, drawing.black) = (grow(regular), thin.map(grow), black.map(grow))
        return drawing
    }
}

let colors = ["black", "label", "blue", "green", "red", "orange", "purple", "gray"]

func read(_ url: URL) throws -> Drawing {
    let file = url.lastPathComponent
    let root = try XMLDocument(contentsOf: url).rootElement()!
    guard root.attribute(forName: "viewBox")?.stringValue == "0 0 20 20" else { fail("\(file): the grid must be 0 0 20 20") }
    func group(_ id: String) -> [Layer]? {
        guard let element = root.elements(forName: "g").first(where: { $0.attribute(forName: "id")?.stringValue == id }) else { return nil }
        return (element.children ?? []).compactMap { $0 as? XMLElement }.map { path in
            func value(_ key: String) -> String? { path.attribute(forName: key)?.stringValue }
            guard path.name == "path", let d = value("d"), let role = value("data-role").flatMap(Role.init) else {
                fail("\(file): every layer is a <path> with d and data-role line, solid, screen or cut")
            }
            let level = Int(value("data-level") ?? "1") ?? 0, color = value("data-color") ?? "label"
            guard (1...3).contains(level), colors.contains(color) else { fail("\(file): data-level is 1 to 3 and data-color one of \(colors)") }
            let part = value("data-part")
            guard part == nil || ["slash", "badge", "enclosure"].contains(part) else { fail("\(file): data-part is slash, badge or enclosure") }
            return Layer(role: role, level: level, color: color, path: outline(d, file: file),
                         width: value("stroke") == nil ? 0 : CGFloat(Double(value("stroke-width") ?? "1") ?? 1),
                         filled: value("fill") != "none", evenOdd: value("fill-rule") == "evenodd", part: part, shape: value("data-shape"), value: value("data-value"))
        }
    }
    guard let regular = group("regular") else { fail("\(file): no regular group") }
    return Drawing(name: url.deletingPathExtension().lastPathComponent, disc: root.attribute(forName: "data-disc")?.stringValue == "true",
                   base: root.attribute(forName: "data-base")?.stringValue, system: root.attribute(forName: "data-system")?.stringValue,
                   draws: root.attribute(forName: "data-draw")?.stringValue != "false",
                   size: root.attribute(forName: "data-size")?.stringValue.flatMap(Double.init).map { CGFloat($0) } ?? 1, regular: regular, thin: group("thin"), black: group("black"))
}

/// How a weight changes the drawing. `line` multiplies the strokes, `solid` the rounding of solid shapes and `dot`
/// the size of small ones; a drawing with its own thin and black groups moves its points instead.
struct Weight {
    var name: String
    var line: CGFloat
    var solid: CGFloat = 1
    var dot: CGFloat = 1
    var gap: CGFloat = 1
    var towards: (group: KeyPath<Drawing, [Layer]?>, amount: CGFloat)?

    static let regular = Weight(name: "Regular", line: 1)
    static let thin = Weight(name: "Thin", line: 0.66, towards: (\.thin, 1))
    /// The regular master of the symbols: they are drawn larger, and this keeps their stroke as wide as Apple's.
    static let symbol = Weight(name: "Regular", line: 0.9, towards: (\.thin, 0.3))
    /// The system draws thin 15% of the way from ultralight to regular, so this master is what makes thin match `thin`.
    static let ultralight = Weight(name: "Ultralight", line: 0.618, towards: (\.thin, 1.1235))
    static let black = Weight(name: "Black", line: 1.8, solid: 1.5, dot: 1.25, gap: 0.8, towards: (\.black, 1))
}

/// The drawing's layers at a weight, each as a region to fill with the nonzero rule. A layer that is only strokes has guides.
func regions(_ drawing: Drawing, _ weight: Weight) -> [(layer: Layer, area: Outline, guides: [Guide])] {
    let moved = weight.towards.flatMap { drawing[keyPath: $0.group] }
    return drawing.regular.enumerated().map { i, layer in
        if let moved, let amount = weight.towards?.amount {
            guard moved.count == drawing.regular.count, layer.width == 0 else { fail("\(drawing.name): its weights have different layers") }
            let path = mix(layer.path, moved[i].path, amount, file: drawing.name)
            return (layer, layer.evenOdd ? nonzero(path) : oriented(path), [])
        }
        var area: Outline = [], guides: [Guide] = []
        if layer.filled {
            let fill = layer.evenOdd || layer.path.count == 1 ? nonzero(layer.path) : oriented(layer.path)
            let box = cgPath(fill).boundingBoxOfPath
            area += layer.role == .solid && layer.width == 0 && max(box.width, box.height) <= 3.5 ? scaled(fill, by: weight.dot) : fill
        }
        if layer.width > 0 {
            let width = switch layer.role {
            case .cut: (layer.width - line) * weight.gap + line * weight.line
            case .line: layer.width * weight.line
            default: layer.width * weight.solid
            }
            let (outline, drawn) = stroke(layer.path, width: width), turned = oriented(outline)
            if !layer.filled {
                guides = turned[0].area * outline[0].area > 0 ? drawn : drawn.map(\.flipped)
            }
            area += turned
        }
        return (layer, area, guides)
    }
}

// MARK: - SF Symbols

/// Template units (100 pt) per grid unit at the medium scale, which gives the drawings the height of Apple's symbols.
let symbolScale: CGFloat = 5.65
/// The three scales, sized as Apple's: its strokes grow less than the symbol, so the small one is drawn a little
/// heavier and the large one a little lighter.
let bands: [(name: String, center: CGFloat, scale: CGFloat, line: CGFloat)] = [
    ("S", (696 + 625.541) / 2, 0.7727, 1.1), ("M", (1126 + 1055.54) / 2, 1, 1), ("L", (1556 + 1485.54) / 2, 1.28, 0.9),
]

func number(_ value: CGFloat, _ digits: Int) -> String {
    var text = String(format: "%.\(digits)f", value)
    while text.contains("."), text.hasSuffix("0") { text.removeLast() }
    if text.hasSuffix(".") { text.removeLast() }
    return text == "-0" ? "0" : text
}

func commands(_ path: CGPath, digits: Int) -> String {
    var d = ""
    func f(_ p: P) -> String { "\(number(p.x, digits)) \(number(p.y, digits))" }
    path.applyWithBlock { element in
        let p = element.pointee.points
        switch element.pointee.type {
        case .moveToPoint: d += "M\(f(p[0]))"
        case .addLineToPoint: d += "L\(f(p[0]))"
        case .addQuadCurveToPoint: d += "Q\(f(p[0])) \(f(p[1]))"
        case .addCurveToPoint: d += "C\(f(p[0])) \(f(p[1])) \(f(p[2]))"
        case .closeSubpath: d += "Z"
        @unknown default: fail("unknown path element")
        }
    }
    return d
}

func symbol(_ original: Drawing) -> String {
    let drawing = original.grown
    struct Part { var role: Role; var level: Int; var color: String; var area: Outline; var guides: [Guide]; var part: String?; var shape: String?; var value: String?; var joined = false }
    func masters(_ line: CGFloat) -> [(Weight, [Part])] { [Weight.ultralight, .symbol, .black].map { master -> (Weight, [Part]) in
        var weight = master
        weight.line *= line
        var parts: [Part] = []
        for (layer, area, guides) in regions(drawing, weight) {
            let role: Role = layer.role == .solid ? .line : layer.role
            if role == .line, let last = parts.last, last.role == .line, last.level == layer.level, last.color == layer.color, last.part == layer.part, last.value == layer.value,
               last.guides.isEmpty == guides.isEmpty {
                let offset = CGFloat(last.area.count)
                parts[parts.count - 1].guides = last.guides.isEmpty || guides.isEmpty ? [] : last.guides + guides.map {
                    Guide(kind: $0.kind, progress: $0.progress, left: $0.left + offset, right: $0.right + offset)
                }
                parts[parts.count - 1].area += area
            } else {
                // A solid piece cannot be drawn like a stroke: it gets its own layer, which still moves with the stroke.
                let joined = role == .line && parts.last.map { $0.role == .line && $0.level == layer.level && $0.color == layer.color && $0.part == layer.part && $0.value == layer.value } == true
                parts.append(Part(role: role, level: layer.level, color: layer.color, area: area, guides: guides, part: layer.part, shape: layer.shape, value: layer.value, joined: joined))
            }
        }
        // Counterclockwise, as in Apple's symbols: the system bends a closed stroke that it draws the other way.
        for i in parts.indices {
            parts[i].area = parts[i].area.map(\.reversed)
            parts[i].guides = parts[i].guides.map(\.flipped)
        }
        return (weight, parts)
    } }
    let level = [1: "primary", 2: "secondary", 3: "tertiary"]
    func multicolor(_ color: String) -> String {
        switch color {
        case "black": "black"
        case "label": "labelColor"
        default: "system\(color.capitalized)Color"
        }
    }
    // Nothing may stick out around a part in front: its cut has to cover all of it, at every weight.
    for (weight, parts) in masters(1) {
        for (cut, part) in zip(parts, parts.dropFirst()) where cut.role == .cut && cut.part == nil && part.role == .line && part.guides.isEmpty {
            let left = cgPath(part.area).normalized(using: .winding).subtracting(cgPath(cut.area).normalized(using: .winding)).boundingBoxOfPath
            guard left.isNull || min(left.width, left.height) < 0.05 else {
                fail("\(drawing.name): at \(weight.name), a part sticks out of the cut under it, which leaves a sliver of what is behind")
            }
        }
    }
    var styles = "", signatures: Set<String> = []
    let layers = masters(1)[0].1, name = "trail.\(drawing.name)"
    for (i, part) in layers.enumerated() {
        // Layers that belong together move together, and are drawn in the order of the file. A cut or a screen goes with the stroke over it.
        let group = layers.indices.filter { $0 > 0 && $0 <= i && !layers[$0].joined && ![.cut, .screen].contains(layers[$0 - 1].role) }.count
        let shared = "trail.\(drawing.base ?? drawing.name)"
        let tags = switch part.part {
        case "slash": "_slash \(name)"
        case "badge": "_badge \(name)"
        case "enclosure": "_enclosure.stroke \(name)" + (part.shape.map { " trail.shape.\($0)" } ?? "")
        default: shared
        }
        let clear = "-sfsymbols-clear-behind:true;-sfsymbols-motion-group:\(group);-sfsymbols-layer-tags:\(tags)\(part.value.map { ";-sfsymbols-variable-threshold:\($0)" } ?? "")", hidden = "opacity:0.0;\(clear)", shown = part.role == .cut ? hidden : clear
        // In one color the screen stays empty, and still hides what is behind it.
        styles += ".monochrome-\(i) {\(part.role == .screen ? hidden : shown)}\n"
        styles += ".multicolor-\(i):\(multicolor(part.color)) {\(shown)}\n.hierarchical-\(i):\(level[part.level]!) {\(shown)}\n"
    }
    let x0: CGFloat = 1392
    var margins = "", glyphs = ""
    for band in bands {
        let scale = symbolScale * band.scale
        for (weight, parts) in masters(band.line) {
            let id = "\(weight.name)-\(band.name)"
            let box = parts.filter { $0.role != .cut }.map { cgPath($0.area).boundingBoxOfPath }.reduce(CGRect.null) { $0.union($1) }
            var place = CGAffineTransform(translationX: x0 - box.minX * scale, y: band.center - 10 * scale).scaledBy(x: scale, y: scale)
            let paths = parts.enumerated().map { i, part in
                let d = commands(cgPath(part.area).copy(using: &place)!, digits: 2)
                let guides = part.guides.isEmpty || !drawing.draws ? "" : " data-clipstroke-keyframes=\"0 " + part.guides.map {
                    "\($0.kind) \(number($0.progress, 5)) \(number($0.left, 5)) \(number($0.right, 5))"
                }.joined(separator: " ") + "\""
                return "<path class=\"monochrome-\(i) multicolor-\(i):\(multicolor(part.color)) hierarchical-\(i):\(level[part.level]!) SFSymbolsPreview007AFF\" d=\"\(d)\"\(guides)/>"
            }
            signatures.insert(paths.map { $0.split(separator: " d=\"")[1].prefix { $0 != "\"" }.filter(\.isLetter) }.joined(separator: "|"))
            glyphs += "<g id=\"\(id)\">\n\(paths.joined(separator: "\n"))\n</g>\n"
            for (side, x) in [("left", x0 - 3), ("right", x0 + box.width * scale + 3)] {
                margins += "<line id=\"\(side)-margin-\(id)\" x1=\"\(number(x, 3))\" x2=\"\(number(x, 3))\" y1=\"\(number(band.center - 60, 3))\" y2=\"\(number(band.center + 60, 3))\"/>\n"
            }
        }
    }
    guard signatures.count == 1 else { fail("\(drawing.name): its weights have different points, the system could not interpolate them") }
    let guides = [("S", "696", "625.541"), ("M", "1126", "1055.54"), ("L", "1556", "1485.54")].map { size, baseline, capline in
        """
        <line id="Baseline-\(size)" x1="263" x2="3036" y1="\(baseline)" y2="\(baseline)"/>
        <line id="Capline-\(size)" x1="263" x2="3036" y1="\(capline)" y2="\(capline)"/>
        """
    }.joined(separator: "\n")
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <!--Generated by scripts/generate-icons.swift from Design/Icons/\(drawing.name).svg. Do not edit.-->
    <svg version="1.1" xmlns="http://www.w3.org/2000/svg" width="3300" height="2200">
    <style>
    \(styles)</style>
    <g id="Notes"><rect height="2200" id="artboard" style="fill:white;opacity:1" width="3300" x="0" y="0"/>
    <text id="template-version" x="3036" y="1933">Template v.7.0</text></g>
    <g id="Guides">
    \(guides)
    \(margins)</g>
    <g id="Symbols">
    \(glyphs)</g>
    </svg>

    """
}

// MARK: - Android and web

/// The drawing with every hidden part cut away. A lower layer still runs a little under the one above it: two edges
/// that only touch leave a light hairline.
func flattened(_ drawing: Drawing, _ weight: Weight) -> [(role: Role, level: Int, area: CGPath)] {
    var parts: [(role: Role, level: Int, area: CGPath)] = []
    for (layer, region, _) in regions(drawing, weight) {
        let area = cgPath(region).normalized(using: .winding)
        let hidden = layer.role == .cut ? area
            : area.subtracting(area.copy(strokingWithWidth: 0.2, lineCap: .round, lineJoin: .round, miterLimit: 10).normalized(using: .winding))
        for i in parts.indices { parts[i].area = parts[i].area.subtracting(hidden) }
        if layer.role == .cut { continue }
        let role: Role = layer.role == .screen ? .screen : .line
        if let i = parts.firstIndex(where: { $0.role == role && $0.level == layer.level }) {
            parts[i].area = parts[i].area.union(area)
        } else {
            parts.append((role, layer.level, area))
        }
    }
    return parts.filter { !$0.area.isEmpty }.sorted { ($0.role == .screen ? 0 : 1) < ($1.role == .screen ? 0 : 1) }
}

func union(_ paths: [CGPath]) -> CGPath { paths.dropFirst().reduce(paths[0]) { $0.union($1) } }

/// A larger icon has a larger box, in the same proportion: at its own size, the stroke is the one of every other icon.
func vectorDrawable(_ path: CGPath, size: CGFloat, source: String) -> String {
    let side = 20 * size, origin = (side - 20) / 2
    var move = CGAffineTransform(translationX: origin, y: origin)
    func text(_ value: CGFloat) -> String { String(format: "%g", Double((value * 100).rounded() / 100)) }
    return """
    <?xml version="1.0" encoding="utf-8"?>
    <!-- Generated by scripts/generate-icons.swift from Design/Icons/\(source).svg. Do not edit. -->
    <vector xmlns:android="http://schemas.android.com/apk/res/android"
        android:width="\(text(24 * size))dp"
        android:height="\(text(24 * size))dp"
        android:viewportWidth="\(text(side))"
        android:viewportHeight="\(text(side))">
      <path
          android:fillColor="@android:color/white"
          android:pathData="\(commands(path.copy(using: &move)!, digits: 2))"/>
    </vector>

    """
}

/// A larger icon passes its box, so the `<svg>` that shows it needs `overflow: visible`.
func webSymbol(_ id: String, _ parts: [(role: Role, level: Int, area: CGPath)]) -> String {
    let paths = parts.map { part in
        let paint = part.role == .screen
            ? "fill=\"var(--trail-icon-screen, currentColor)\" fill-opacity=\"var(--trail-icon-screen-opacity, .28)\""
            : "fill=\"var(--trail-icon-\(part.level), currentColor)\""
        return "<path \(paint) d=\"\(commands(part.area, digits: 2))\"/>"
    }
    return "<symbol id=\"\(id)\" viewBox=\"0 0 20 20\" overflow=\"visible\">\(paths.joined())</symbol>"
}

// MARK: - Output

let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let source = root.appending(path: "Design/Icons"), generated = "Design/Icons/Generated"
let drawings = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
    .filter { $0.pathExtension == "svg" }.sorted { $0.lastPathComponent < $1.lastPathComponent }.map(read)

var files: [String: String] = [:]
let info = "\"info\" : { \"author\" : \"xcode\", \"version\" : 1 }"
let catalog = "\(generated)/Apple/Symbols.xcassets"
files["\(catalog)/Contents.json"] = "{ \(info) }\n"
var sprite: [String] = []
for drawing in drawings {
    let symbolName = "trail.\(drawing.name)", drawableName = "trail_" + drawing.name.replacingOccurrences(of: "-", with: "_")
    guard drawing.system == nil else {
        sprite.append(webSymbol(drawing.name, flattened(drawing.grown, .regular)))
        continue
    }
    files["\(catalog)/\(symbolName).symbolset/\(symbolName).svg"] = symbol(drawing)
    files["\(catalog)/\(symbolName).symbolset/Contents.json"] = "{ \(info), \"symbols\" : [ { \"filename\" : \"\(symbolName).svg\", \"idiom\" : \"universal\" } ] }\n"

    let parts = flattened(drawing.grown, .regular)
    func drawable(_ suffix: String, _ parts: [(role: Role, level: Int, area: CGPath)]) {
        files["\(generated)/Android/drawable/\(drawableName)\(suffix).xml"] = vectorDrawable(union(parts.map(\.area)), size: drawing.size, source: drawing.name)
    }
    drawable("", parts.filter { $0.role != .screen })
    sprite.append(webSymbol(drawing.name, parts))
    if drawing.disc {
        let thin = flattened(drawing.grown, .thin)
        drawable("_outline", thin.filter { $0.role != .screen })
        drawable("_screen", thin.filter { $0.role == .screen })
        sprite.append(webSymbol("\(drawing.name)-disc", thin))
    }
}
files["\(generated)/Apple/TrailIcons.swift"] = """
// Generated by scripts/generate-icons.swift from Design/Icons. Do not edit.
import Foundation

/// Trail's own icons as SF Symbols. Draw them with `DeviceSymbol.image` or `Image(symbol:)`.
public enum TrailIcons {
    public static let bundle = Bundle.module

    public static let names: Set<String> = [
\(drawings.filter { $0.system == nil }.map { "        \"trail.\($0.name)\"," }.joined(separator: "\n"))
    ]
}

"""
files["\(generated)/Web/trail-icons.svg"] = """
<!-- Generated by scripts/generate-icons.swift from Design/Icons. Do not edit. -->
<svg xmlns="http://www.w3.org/2000/svg">
\(sprite.joined(separator: "\n"))
</svg>

"""

func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
let folder = root.appending(path: generated)
try? FileManager.default.removeItem(at: folder)
for (path, text) in files {
    let url = root.appending(path: path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}
var sources = ["scripts/generate-icons.swift": hash(try Data(contentsOf: URL(filePath: #filePath)))]
for drawing in drawings { sources["Design/Icons/\(drawing.name).svg"] = hash(try Data(contentsOf: source.appending(path: "\(drawing.name).svg"))) }
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
/// The hash comes first, as in `shasum`: a name such as `key.svg` before a hash looks like a secret to a scanner.
func lines(_ hashes: [String: String]) -> [String] { hashes.sorted { $0.key < $1.key }.map { "\($0.value)  \($0.key)" } }
let manifest = try encoder.encode(["sources": lines(sources), "generated": lines(files.mapValues { hash(Data($0.utf8)) })])
try (manifest + Data("\n".utf8)).write(to: folder.appending(path: "manifest.json"))
print("\(drawings.count) drawings, \(files.count) files in \(generated)")
