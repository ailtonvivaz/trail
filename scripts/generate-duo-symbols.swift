// Generates Trail's own iPhone Duo symbol templates, which the shared TrailMirror module falls back to on a
// system whose SF Symbols predate release 2026.2 (iOS/macOS 27.2; iOS 26, 27.0 and 27.1 lack the native ones):
//   trail.iphone.duo · trail.iphone.duo.seated · trail.iphone.duo.standing.landscape
//   trail.iphone.duo.open.partial.landscape · trail.iphone.duo.open.landscape
//
//   swift scripts/generate-duo-symbols.swift
//
// Original Trail drawing: every glyph is composed here from CoreGraphics primitives (rounded polygons, circles,
// capsules; holes by reversed winding, no boolean ops). No Apple artwork is read, embedded or traced; the poses
// (closed phone, laptop-like, tent, half-open book, fully open) are drawn as the device looks, with sizes,
// stroke and corner treatment set so the copies sit next to the native symbols at the same size and weight.
//
// Each glyph has an outline (frame, camera dot, home bar) = `monochrome-0 hierarchical-0:primary`, and a
// screen fill = `hierarchical-1:tertiary` only (not monochrome: a filled screen reads as a solid block in
// menus). The fill is the frame's inner hole with the dot and the bar cut out, so no part overlaps another.
// Ultralight, Regular and Black are built from the same construction with only the numbers changed, so the
// commands match point for point and the system can interpolate weights.
//
// Writes Sources/Client/TrailMirror/Resources/Symbols.xcassets.
import CoreGraphics
import Foundation

// MARK: - Geometry helpers (template units, point size 100, y down)

typealias P = CGPoint

/// A closed polygon with a rounding radius per corner. Clockwise points (y down) = a filled outline.
struct Shape {
    var pts: [P]
    var rs: [CGFloat]
    init(pts: [P], rs: [CGFloat]) { self.pts = pts; self.rs = rs }
    init(pts: [P], r: CGFloat) { self.init(pts: pts, rs: Array(repeating: r, count: pts.count)) }
}

/// Tangent-arc path through the polygon (works for convex and reflex corners). `reversed` flips the
/// winding, which turns the subpath into a hole under the nonzero rule: the glyph never needs a boolean
/// op, so every weight keeps the same commands in the same order (a requirement for interpolation).
func path(_ shape: Shape, reversed: Bool = false) -> CGPath {
    let pts = reversed ? Array(shape.pts.reversed()) : shape.pts
    let rs = reversed ? Array(shape.rs.reversed()) : shape.rs
    let n = pts.count
    let p = CGMutablePath()
    p.move(to: P(x: (pts[0].x + pts[1].x) / 2, y: (pts[0].y + pts[1].y) / 2))
    for i in 1...n { p.addArc(tangent1End: pts[i % n], tangent2End: pts[(i + 1) % n], radius: rs[i % n]) }
    p.closeSubpath()
    return p
}

/// The polygon moved inward by `d` (offset every edge, intersect neighbours).
func inset(_ pts: [P], by d: CGFloat) -> [P] {
    let n = pts.count
    var area: CGFloat = 0
    for i in 0..<n { let a = pts[i], b = pts[(i + 1) % n]; area += a.x * b.y - b.x * a.y }
    var lines: [(p: P, v: P)] = []
    for i in 0..<n {
        let a = pts[i], b = pts[(i + 1) % n]
        let v = P(x: b.x - a.x, y: b.y - a.y)
        let len = hypot(v.x, v.y)
        let normal = area > 0 ? P(x: -v.y / len, y: v.x / len) : P(x: v.y / len, y: -v.x / len)
        lines.append((P(x: a.x + normal.x * d, y: a.y + normal.y * d), v))
    }
    return (0..<n).map { i in
        let l1 = lines[(i + n - 1) % n], l2 = lines[i]
        let cross = l1.v.x * l2.v.y - l1.v.y * l2.v.x
        let t = ((l2.p.x - l1.p.x) * l2.v.y - (l2.p.y - l1.p.y) * l2.v.x) / cross
        return P(x: l1.p.x + l1.v.x * t, y: l1.p.y + l1.v.y * t)
    }
}

func rect(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) -> [P] {
    [P(x: x0, y: y0), P(x: x1, y: y0), P(x: x1, y: y1), P(x: x0, y: y1)]
}

func disc(_ c: P, _ d: CGFloat) -> Shape { Shape(pts: rect(c.x - d / 2, c.y - d / 2, c.x + d / 2, c.y + d / 2), r: d / 2) }

func capsule(center c: P, width: CGFloat, height: CGFloat) -> Shape {
    Shape(pts: rect(c.x - width / 2, c.y - height / 2, c.x + width / 2, c.y + height / 2), r: height / 2)
}

// MARK: - Weights

/// The three masters the system interpolates every weight from. Each pose picks its numbers per master
/// with `Metrics.v(ultralight, regular, black)`; only the numbers differ, never the construction.
let weights: [(name: String, master: Int)] = [("Ultralight", 0), ("Regular", 1), ("Black", 2)]

/// A glyph: the outline layer and the screen fill layer, local coordinates.
struct Glyph { var primary: CGPath; var fill: CGPath }

/// Everything a pose shares: the frame stroke and the camera dot / home bar sizes, per master.
struct Metrics {
    let master: Int
    func v(_ ultralight: CGFloat, _ regular: CGFloat, _ black: CGFloat) -> CGFloat { [ultralight, regular, black][master] }
    var s: CGFloat { v(2.4, 7.8, 18) }            // frame stroke
    var dot: CGFloat { v(7.8, 8.5, 12) }          // camera dot diameter
    var dotGap: CGFloat { v(8, 6, 6) }            // inner frame edge → dot
    var bar: CGFloat { v(2.6, 4.6, 6.7) }         // home bar thickness
    var barGap: CGFloat { v(3, 4, 4.7) }          // inner bottom edge → bar
    /// Inner corner of a hole whose outer corner is `r` (a little tighter than concentric, like a device's
    /// screen inside its bezel).
    func inner(_ r: CGFloat) -> CGFloat { max(r - 0.6 * s, 1) }
}

/// Frame ring = outer outline with the holes cut by reversed winding; `details` (dot, bar) sit inside a
/// hole. The fill is each of `fills` (default: the holes) with the details cut out the same way.
/// `extras` are more outlines unioned under the nonzero rule (they may overlap the frame's ring), and
/// `extraHoles` are cut from them.
func assemble(outer: Shape, holes: [Shape], details: [Shape], fills: [Shape]? = nil, extras: [Shape] = [], extraHoles: [Shape] = []) -> Glyph {
    let primary = CGMutablePath()
    primary.addPath(path(outer))
    for hole in holes { primary.addPath(path(hole, reversed: true)) }
    for d in details { primary.addPath(path(d)) }
    for e in extras { primary.addPath(path(e)) }
    for h in extraHoles { primary.addPath(path(h, reversed: true)) }
    let fill = CGMutablePath()
    for f in fills ?? holes {
        fill.addPath(path(f))
        for d in details where d.pts.allSatisfy({ p in f.pts.map(\.x).min()! < p.x && p.x < f.pts.map(\.x).max()! && f.pts.map(\.y).min()! < p.y && p.y < f.pts.map(\.y).max()! }) {
            fill.addPath(path(d, reversed: true))
        }
    }
    return Glyph(primary: primary, fill: fill)
}

/// Home bar centred at `x`, sitting `barGap` above the inner bottom edge `innerBottom`.
func homeBar(_ m: Metrics, x: CGFloat, innerBottom: CGFloat, width: CGFloat) -> Shape {
    capsule(center: P(x: x, y: innerBottom - m.barGap - m.bar / 2), width: width, height: m.bar)
}

// MARK: - Poses

/// Closed: a portrait slab. The left edge is the hinge (straight, small corners); the right corners are
/// the device's large rounded ones. Camera dot top right, home bar at the bottom.
func closedPose(_ m: Metrics) -> Glyph {
    let W = m.v(58, 67.8, 84.2), H = m.v(85.2, 89.8, 108.2), s = m.s
    let big = m.v(15, 16.5, 22), hinge = m.v(2.5, 3, 7.5), hingeInner = m.v(0.8, 1, 1.5)
    let outer = Shape(pts: rect(0, 0, W, H), rs: [hinge, big, big, hinge])
    let hole = Shape(pts: rect(s, s, W - s, H - s), rs: [hingeInner, m.inner(big), m.inner(big), hingeInner])
    let dot = disc(P(x: W - s - m.dotGap - m.dot / 2, y: s + m.dotGap + m.dot / 2), m.dot)
    let bar = homeBar(m, x: W / 2, innerBottom: H - s, width: m.v(17.8, 24.2, 24.7))
    return assemble(outer: outer, holes: [hole], details: [dot, bar])
}

/// Fully open: one wide landscape screen, every corner equally round, home bar at the bottom.
func openPose(_ m: Metrics) -> Glyph {
    let W = m.v(106, 111.2, 128.2), H = m.v(85.2, 89.8, 108.2), r = m.v(15, 17, 22), s = m.s
    let hole = Shape(pts: rect(s, s, W - s, H - s), r: m.inner(r))
    let bar = homeBar(m, x: W / 2, innerBottom: H - s, width: m.v(24, 31.7, 28.7))
    return assemble(outer: Shape(pts: rect(0, 0, W, H), r: r), holes: [hole], details: [bar])
}

/// Half open (book): a wide panel whose top and bottom edges dip in a shallow V toward the hinge in the
/// middle; straight sides, rounded corners, one screen.
func partialPose(_ m: Metrics) -> Glyph {
    let r = m.v(11, 13.5, 18), s = m.s
    // The corner arcs pull the ink in by about 0.16 r at the top and bottom; the polygon makes up for it.
    let W = m.v(100.5, 106, 125.2), H = m.v(84.8, 89.8, 108) + 0.32 * r
    let D = m.v(5.8, 5.8, 6.5) + 0.16 * r, mid = W / 2, rv = m.v(5, 6, 8)
    let pts = [P(x: 0, y: 0), P(x: mid, y: D), P(x: W, y: 0), P(x: W, y: H), P(x: mid, y: H - D), P(x: 0, y: H)]
    let outer = Shape(pts: pts, rs: [r, rv, r, r, rv, r])
    let hole = Shape(pts: inset(pts, by: s), rs: [m.inner(r), rv + 0.5 * s, m.inner(r), m.inner(r), rv + 0.5 * s, m.inner(r)])
    return assemble(outer: outer, holes: [hole], details: [])
}

/// Seated (laptop-like): one frame. The upper half stands upright with rounded top corners; below a soft
/// knee the sides flare outward to a wide flat bottom, the lower half seen lying in perspective. The
/// screen fills the whole inside; home bar near the bottom.
func seatedPose(_ m: Metrics) -> Glyph {
    let Wu = m.v(85, 82.2, 107.2), H = m.v(88.8, 88.8, 109), K = m.v(50, 52.3, 61.9), slope = m.v(0.36, 0.41, 0.43), s = m.s
    let top = m.v(13.6, 14.5, 19), knee = m.v(4, 5, 6), foot = m.v(6.9, 7.9, 14)
    let flare = slope * (H - K)
    let pts = [P(x: 0, y: 0), P(x: Wu, y: 0), P(x: Wu, y: K), P(x: Wu + flare, y: H), P(x: -flare, y: H), P(x: 0, y: K)]
    let outer = Shape(pts: pts, rs: [top, top, knee, foot, foot, knee])
    let hole = Shape(pts: inset(pts, by: s), rs: [m.inner(top), m.inner(top), knee + 0.5 * s, m.inner(foot), m.inner(foot), knee + 0.5 * s])
    let bar = homeBar(m, x: Wu / 2, innerBottom: H - s, width: m.v(23.3, 26.5, 28.5))
    return assemble(outer: outer, holes: [hole], details: [bar])
}

/// Standing (tent): the front panel seen leaning, its hinge edge on top (small corners) and its large
/// rounded corners at the bottom, camera dot near the bottom right. The back panel shows as a narrow
/// open wedge to the right, sharing the hinge at the top right and ending a little above the front's
/// bottom. The back is a second outline unioned over the front's right edge; its hole is cut flush with
/// that edge so the wedge stays open and the front's stroke stays whole.
func standingPose(_ m: Metrics) -> Glyph {
    let H = m.v(58, 64.8, 84), s = m.s
    let xL = m.v(7, 7.7, 9.2), slopeL = m.v(0.163, 0.152, 0.15)          // front left edge
    let xR = m.v(76.2, 83.2, 106.75), slopeR = m.v(0.1, 0.1, 0.09)       // front right edge (outer)
    let reach = m.v(0.7, 2.3, 8.5), slopeB = m.v(0.207, 0.25, 0.24)      // back right edge
    let yB = m.v(52.2, 58.8, 79.5), sB = 0.9 * s                          // back bottom, back stroke
    let rHinge = m.v(2.5, 3, 6), rFootL = m.v(12, 14, 19), rFootR = m.v(10, 12, 14)
    let rPeak = m.v(3.5, 6, 11), rBackFoot = m.v(7, 9.5, 13)
    func front(_ y: CGFloat) -> CGFloat { xR - slopeR * y }
    func back(_ y: CGFloat) -> CGFloat { xR + reach + slopeB * y }

    let frontPts = [P(x: xL, y: 0), P(x: xR, y: 0), P(x: front(H), y: H), P(x: xL - slopeL * H, y: H)]
    let outer = Shape(pts: frontPts, rs: [rHinge, 2, rFootR, rFootL])
    let hole = Shape(pts: inset(frontPts, by: s), rs: [1, 1, m.inner(rFootR), m.inner(rFootL)])

    // The back's left edge runs inside the front's right stroke, so the union adds no seam.
    let backPts = [P(x: xR - s / 2, y: 0), P(x: back(0), y: 0), P(x: back(yB), y: yB), P(x: front(yB) - s / 2, y: yB)]
    let backShape = Shape(pts: backPts, rs: [1, rPeak, rBackFoot, 1])
    // Wedge: flush with the front's outer edge on the left, the back's stroke on the right and bottom.
    let yH = yB - sB, shift = sB * sqrt(1 + slopeB * slopeB), eps: CGFloat = 0.3
    let apexY = (xR - eps - (xR + reach - shift)) / (slopeB + slopeR)
    let wedge = Shape(pts: [P(x: front(apexY) - eps, y: apexY), P(x: back(yH) - shift, y: yH), P(x: front(yH) - eps, y: yH)],
                      rs: [0.5, max(rBackFoot - 0.6 * sB, 1.5), 0.5])

    let inner = inset(frontPts, by: s)
    let dotY = H - s - m.dotGap - m.dot / 2
    let innerRight = inner[1].x + (inner[2].x - inner[1].x) * (dotY - inner[1].y) / (inner[2].y - inner[1].y)
    let dot = disc(P(x: innerRight - m.dotGap - m.dot / 2, y: dotY), m.dot)
    return assemble(outer: outer, holes: [hole], details: [dot], extras: [backShape], extraHoles: [wedge])
}

let poses: [(name: String, build: (Metrics) -> Glyph)] = [
    ("iphone.duo", closedPose),
    ("iphone.duo.seated", seatedPose),
    ("iphone.duo.standing.landscape", standingPose),
    ("iphone.duo.open.partial.landscape", partialPose),
    ("iphone.duo.open.landscape", openPose),
]

// MARK: - Template

let originX: CGFloat = 1392
let smallScale: CGFloat = 0.7727

func commands(_ path: CGPath) -> (d: String, signature: String) {
    var d = "", sig = ""
    func f(_ q: CGPoint) -> String { String(format: "%.3f %.3f", q.x, q.y) }
    path.applyWithBlock { element in
        let p = element.pointee.points
        switch element.pointee.type {
        case .moveToPoint: d += "M\(f(p[0]))"; sig += "M"
        case .addLineToPoint: d += "L\(f(p[0]))"; sig += "L"
        case .addQuadCurveToPoint: d += "Q\(f(p[0])) \(f(p[1]))"; sig += "Q"
        case .addCurveToPoint: d += "C\(f(p[0])) \(f(p[1])) \(f(p[2]))"; sig += "C"
        case .closeSubpath: d += "Z"; sig += "Z"
        @unknown default: break
        }
    }
    return (d, sig)
}

struct Placed { var paths: String; var left: CGFloat; var right: CGFloat; var signature: String }

/// Centers the glyph on the band's vertical middle and starts it at `originX`.
func place(_ g: Glyph, centerY: CGFloat, scale: CGFloat) -> Placed {
    let box = g.primary.boundingBoxOfPath
    var t = CGAffineTransform(translationX: originX, y: centerY).scaledBy(x: scale, y: scale).translatedBy(x: -box.minX, y: -box.midY)
    let primary = commands(g.primary.copy(using: &t)!)
    let fill = commands(g.fill.copy(using: &t)!)
    let svg = """
    <path class="monochrome-0 hierarchical-0:primary SFSymbolsPreview007AFF" d="\(primary.d)"/>
    <path class="hierarchical-1:tertiary SFSymbolsPreviewFF8500" d="\(fill.d)"/>
    """
    let margin: CGFloat = 3
    return Placed(paths: svg, left: originX - margin, right: originX + box.width * scale + margin, signature: primary.signature + "|" + fill.signature)
}

func generate(_ name: String, build: (Metrics) -> Glyph) -> String {
    let centerS = (696 + 625.541) / 2, centerM = (1126 + 1055.54) / 2
    // Ultralight-S, Regular-S and Black-S are what the system interpolates every weight from; the M band too.
    var glyphs: [(String, Placed)] = []
    // The system derives the weights between the masters from the S band and scales them up, so S is the
    // M drawing scaled by `smallScale` (what the SF Symbols app does when it sizes S from M).
    for (band, center, scale) in [("S", centerS, smallScale), ("M", centerM, 1)] {
        for w in weights { glyphs.append(("\(w.name)-\(band)", place(build(Metrics(master: w.master)), centerY: center, scale: scale))) }
    }
    let signatures = Set(glyphs.map { $0.1.signature })
    if signatures.count != 1 { FileHandle.standardError.write(Data("WARNING \(name): weights are not path-compatible (\(signatures.count) signatures)\n".utf8)) }
    let margins = glyphs.map { weight, g in
        """
        <line id="left-margin-\(weight)" x1="\(g.left)" x2="\(g.left)" y1="1030.79" y2="1150.12" stroke="#00AEEF" stroke-width="0.5"/>
        <line id="right-margin-\(weight)" x1="\(g.right)" x2="\(g.right)" y1="1030.79" y2="1150.12" stroke="#00AEEF" stroke-width="0.5"/>
        """
    }.joined(separator: "\n")
    let symbols = glyphs.map { weight, g in "<g id=\"\(weight)\">\n\(g.paths)\n</g>" }.joined(separator: "\n")
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
    <!--trail.\(name): original Trail drawing generated by scripts/generate-duo-symbols.swift (Ultralight, Regular, Black)-->
    <svg version="1.1" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="3300" height="2200">
    <!--glyph: "", point size: 100.0, template writer version: "trail-symgen 1"-->
    <g id="Notes"><rect height="2200" id="artboard" style="fill:white;opacity:1" width="3300" x="0" y="0"/>
    <text id="template-version" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;" transform="matrix(1 0 0 1 2952 1933)">Template v.5.0</text>
    </g>
    <g id="Guides">
    <line id="Baseline-S" x1="263" x2="3036" y1="696" y2="696" stroke="#27AAE1" stroke-width="0.5"/>
    <line id="Capline-S" x1="263" x2="3036" y1="625.541" y2="625.541" stroke="#27AAE1" stroke-width="0.5"/>
    <line id="Baseline-M" x1="263" x2="3036" y1="1126" y2="1126" stroke="#27AAE1" stroke-width="0.5"/>
    <line id="Capline-M" x1="263" x2="3036" y1="1055.54" y2="1055.54" stroke="#27AAE1" stroke-width="0.5"/>
    <line id="Baseline-L" x1="263" x2="3036" y1="1556" y2="1556" stroke="#27AAE1" stroke-width="0.5"/>
    <line id="Capline-L" x1="263" x2="3036" y1="1485.54" y2="1485.54" stroke="#27AAE1" stroke-width="0.5"/>
    \(margins)
    </g>
    <g id="Symbols">
    \(symbols)
    </g>
    </svg>
    """
}

let scriptURL = URL(fileURLWithPath: #filePath)
let catalog = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "Sources/Client/TrailMirror/Resources/Symbols.xcassets")
try! FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
try! (#"{ "info" : { "author" : "xcode", "version" : 1 } }"# + "\n")
    .write(to: catalog.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
for pose in poses {
    let symbol = "trail.\(pose.name)"
    let set = catalog.appending(path: "\(symbol).symbolset")
    try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
    try! generate(pose.name, build: pose.build).write(to: set.appending(path: "\(symbol).svg"), atomically: true, encoding: .utf8)
    let contents = #"{ "info" : { "author" : "xcode", "version" : 1 }, "symbols" : [ { "filename" : "NAME.svg", "idiom" : "universal" } ] }"#
    try! (contents.replacingOccurrences(of: "NAME", with: symbol) + "\n")
        .write(to: set.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
}
print("Wrote \(poses.count) symbols to \(catalog.path)")
