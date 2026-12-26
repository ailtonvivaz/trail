// Generates every platform's icons from the drawings in Design/Icons:
//
//   swift scripts/generate-icons.swift
//
//   Design/Icons/<name>.svg                      the drawing, the only file to edit (see Design/Icons/README.md)
//   Design/Icons/Generated/Apple                 SF Symbols, `trail.<name>`, in layers and in every weight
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

/// The outline of a round stroke. Its points depend only on the path, never on the width.
func stroke(_ path: Outline, width: CGFloat) -> Outline {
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

    /// One side of the path, joins included.
    func side(_ segments: [Segment], closed: Bool) -> [Segment] {
        var out: [Segment] = []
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
            guard i + 1 < segments.count || closed else { continue }
            let next = segments[(i + 1) % segments.count].tangents.0, angle = turn(t1, next)
            if abs(angle) < 0.02 { continue }
            let vertex = segment.end
            if angle > 0 { out += arc(vertex, t1, angle) } else {
                out += [.line(b, vertex), .line(vertex, offset(vertex, next))]
            }
        }
        return out
    }

    return path.flatMap { subpath -> Outline in
        var segments = subpath.segments
        if subpath.closed, let a = segments.last?.end, let b = segments.first?.start { segments.append(.line(a, b)) }
        segments = segments.filter { hypot($0.end.x - $0.start.x, $0.end.y - $0.start.y) > 1e-4 }.flatMap(\.pieces)
        guard let first = segments.first, let last = segments.last else { return [] }
        let back = segments.reversed().map(\.reversed)
        if subpath.closed {
            return [Subpath(segments: side(segments, closed: true), closed: true), Subpath(segments: side(back, closed: true), closed: true)]
        }
        return [Subpath(segments: side(segments, closed: false) + arc(last.end, last.tangents.1, .pi)
                + side(back, closed: false) + arc(first.start, back[back.count - 1].tangents.1, .pi), closed: true)]
    }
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

func scaled(_ path: Outline, by k: CGFloat) -> Outline {
    let box = cgPath(path).boundingBoxOfPath
    func s(_ p: P) -> P { P(x: box.midX + (p.x - box.midX) * k, y: box.midY + (p.y - box.midY) * k) }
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
}

struct Drawing {
    var name: String
    /// A device that the lists show on a disc, where its outline and its screen take separate colors.
    var disc: Bool
    var regular: [Layer]
    var thin: [Layer]?
    var black: [Layer]?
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
            return Layer(role: role, level: level, color: color, path: outline(d, file: file),
                         width: value("stroke") == nil ? 0 : CGFloat(Double(value("stroke-width") ?? "1") ?? 1),
                         filled: value("fill") != "none", evenOdd: value("fill-rule") == "evenodd")
        }
    }
    guard let regular = group("regular") else { fail("\(file): no regular group") }
    return Drawing(name: url.deletingPathExtension().lastPathComponent, disc: root.attribute(forName: "data-disc")?.stringValue == "true",
                   regular: regular, thin: group("thin"), black: group("black"))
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

/// The drawing's layers at a weight, each as a region to fill with the nonzero rule.
func regions(_ drawing: Drawing, _ weight: Weight) -> [(layer: Layer, area: Outline)] {
    let moved = weight.towards.flatMap { drawing[keyPath: $0.group] }
    return drawing.regular.enumerated().map { i, layer in
        if let moved, let amount = weight.towards?.amount {
            guard moved.count == drawing.regular.count, layer.width == 0 else { fail("\(drawing.name): its weights have different layers") }
            let path = mix(layer.path, moved[i].path, amount, file: drawing.name)
            return (layer, layer.evenOdd ? nonzero(path) : oriented(path))
        }
        var area: Outline = []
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
            area += oriented(stroke(layer.path, width: width))
        }
        return (layer, area)
    }
}

// MARK: - SF Symbols

/// Template units (100 pt) per grid unit at the medium scale, which gives the drawings the height of Apple's symbols,
/// and the two scales drawn. The system interpolates the
/// weights of a scale from its masters; without the medium ones it derives them from the small and thins the strokes.
let symbolScale: CGFloat = 5.65
let bands: [(name: String, center: CGFloat, scale: CGFloat)] = [("S", (696 + 625.541) / 2, 0.7727), ("M", (1126 + 1055.54) / 2, 1)]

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

func symbol(_ drawing: Drawing) -> String {
    struct Part { var role: Role; var level: Int; var color: String; var area: Outline }
    let masters = [Weight.ultralight, .symbol, .black].map { weight -> (Weight, [Part]) in
        var parts: [Part] = []
        for (layer, area) in regions(drawing, weight) {
            let role: Role = layer.role == .solid ? .line : layer.role
            if role == .line, let last = parts.last, last.role == .line, last.level == layer.level, last.color == layer.color {
                parts[parts.count - 1].area += area
            } else {
                parts.append(Part(role: role, level: layer.level, color: layer.color, area: area))
            }
        }
        return (weight, parts)
    }
    let level = [1: "primary", 2: "secondary", 3: "tertiary"]
    func multicolor(_ color: String) -> String {
        switch color {
        case "black": "black"
        case "label": "labelColor"
        default: "system\(color.capitalized)Color"
        }
    }
    var styles = "", signatures: Set<String> = []
    for (i, part) in masters[0].1.enumerated() {
        let clear = "-sfsymbols-clear-behind:true", hidden = "opacity:0.0;\(clear)", shown = part.role == .cut ? hidden : clear
        // In one color the screen stays empty, and still hides what is behind it.
        styles += ".monochrome-\(i) {\(part.role == .screen ? hidden : shown)}\n"
        styles += ".multicolor-\(i):\(multicolor(part.color)) {\(shown)}\n.hierarchical-\(i):\(level[part.level]!) {\(shown)}\n"
    }
    let x0: CGFloat = 1392
    var margins = "", glyphs = ""
    for band in bands {
        let scale = symbolScale * band.scale
        for (weight, parts) in masters {
            let id = "\(weight.name)-\(band.name)"
            let box = parts.filter { $0.role != .cut }.map { cgPath($0.area).boundingBoxOfPath }.reduce(CGRect.null) { $0.union($1) }
            var place = CGAffineTransform(translationX: x0 - box.minX * scale, y: band.center - 10 * scale).scaledBy(x: scale, y: scale)
            let paths = parts.enumerated().map { i, part in
                let d = commands(cgPath(part.area).copy(using: &place)!, digits: 2)
                return "<path class=\"monochrome-\(i) multicolor-\(i):\(multicolor(part.color)) hierarchical-\(i):\(level[part.level]!) SFSymbolsPreview007AFF\" d=\"\(d)\"/>"
            }
            signatures.insert(paths.map { $0.split(separator: " d=\"")[1].filter(\.isLetter) }.joined(separator: "|"))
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
    <text id="template-version" x="3036" y="1933">Template v.5.0</text></g>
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
    for (layer, region) in regions(drawing, weight) {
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

func vectorDrawable(_ path: CGPath, source: String) -> String {
    """
    <?xml version="1.0" encoding="utf-8"?>
    <!-- Generated by scripts/generate-icons.swift from Design/Icons/\(source).svg. Do not edit. -->
    <vector xmlns:android="http://schemas.android.com/apk/res/android"
        android:width="24dp"
        android:height="24dp"
        android:viewportWidth="20"
        android:viewportHeight="20">
      <path
          android:fillColor="@android:color/white"
          android:pathData="\(commands(path, digits: 2))"/>
    </vector>

    """
}

func webSymbol(_ id: String, _ parts: [(role: Role, level: Int, area: CGPath)]) -> String {
    let paths = parts.map { part in
        let paint = part.role == .screen
            ? "fill=\"var(--trail-icon-screen, currentColor)\" fill-opacity=\"var(--trail-icon-screen-opacity, .28)\""
            : "fill=\"var(--trail-icon-\(part.level), currentColor)\""
        return "<path \(paint) d=\"\(commands(part.area, digits: 2))\"/>"
    }
    return "<symbol id=\"\(id)\" viewBox=\"0 0 20 20\">\(paths.joined())</symbol>"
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
    files["\(catalog)/\(symbolName).symbolset/\(symbolName).svg"] = symbol(drawing)
    files["\(catalog)/\(symbolName).symbolset/Contents.json"] = "{ \(info), \"symbols\" : [ { \"filename\" : \"\(symbolName).svg\", \"idiom\" : \"universal\" } ] }\n"

    let parts = flattened(drawing, .regular)
    func drawable(_ suffix: String, _ parts: [(role: Role, level: Int, area: CGPath)]) {
        files["\(generated)/Android/drawable/\(drawableName)\(suffix).xml"] = vectorDrawable(union(parts.map(\.area)), source: drawing.name)
    }
    drawable("", parts.filter { $0.role != .screen })
    sprite.append(webSymbol(drawing.name, parts))
    if drawing.disc {
        let thin = flattened(drawing, .thin)
        drawable("_outline", thin.filter { $0.role != .screen })
        drawable("_screen", thin.filter { $0.role == .screen })
        sprite.append(webSymbol("\(drawing.name)-disc", thin))
    }
}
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
let manifest = try encoder.encode(["sources": sources, "generated": files.mapValues { hash(Data($0.utf8)) }])
try (manifest + Data("\n".utf8)).write(to: folder.appending(path: "manifest.json"))
print("\(drawings.count) drawings, \(files.count) files in \(generated)")
