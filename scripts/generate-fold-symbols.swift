// Generates Trail's own Android foldable (Pixel Fold family) symbol templates, drawn for the sidebar's device
// artwork and the fold pose pill:
//   trail.fold.closed · trail.fold.laptop · trail.fold.book · trail.fold.open
// (a Pixel Fold has no tent, so there is no fourth pose glyph; the iPhone Duo keeps Apple's symbols.)
//
//   swift scripts/generate-fold-symbols.swift
//
// Original Trail drawing, composed here from CoreGraphics primitives exactly like `generate-duo-symbols.swift`
// (same helpers, same layers: outline = `monochrome-0 hierarchical-0:primary`, screen = `hierarchical-1:tertiary`,
// Ultralight/Regular/Black masters). No Apple artwork is read, embedded or traced. What differs from the Duo is
// the device, traced from the Pixel Fold's real poses: one continuous screen with a punch-hole and no home bar; a tall
// slim closed phone hinged on the left, a near-square open display, a portrait book folding inward and a wide
// landscape laptop.
//
// Writes Sources/Client/TrailMirror/Resources/Symbols.xcassets (Desktop and Remote share it through `DeviceSymbol`)
// and the inspector mock's Symbols.xcassets.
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
// Each outline is traced from the Pixel Fold's real poses (the Fold3D model renders in
// the contact sheets), not from the Duo: one continuous
// inner screen (no home bar), a punch-hole camera, and the proportions of the actual device in each pose.

/// Closed: the outer cover seen from the front, a tall slim phone (about 2:1). The hinge runs down the left
/// edge, so the left corners are tight and the right ones round; punch-hole centred at the top.
func closedPose(_ m: Metrics) -> Glyph {
    let W = m.v(42, 46, 56), H = m.v(85.2, 89.8, 108.2), s = m.s
    let r = m.v(11, 13, 17), spine = m.v(3, 4, 6)
    let pts = rect(0, 0, W, H)
    let outer = Shape(pts: pts, rs: [spine, r, r, spine])
    let hole = Shape(pts: inset(pts, by: s), rs: [1, m.inner(r), m.inner(r), 1])
    let dotD = m.v(7.2, 7.6, 8.5)
    let dot = disc(P(x: W / 2, y: s + m.dotGap + dotD / 2), dotD)
    return assemble(outer: outer, holes: [hole], details: [dot])
}

/// Fully open (portrait, as the pill shows it): one continuous near-square screen (about 0.97:1), every corner
/// equally round, no crease. Punch-hole top right, on the right panel.
func openPose(_ m: Metrics) -> Glyph {
    let W = m.v(83, 87.5, 105.5), H = m.v(85.2, 89.8, 108.2), r = m.v(15, 17, 22), s = m.s
    let hole = Shape(pts: rect(s, s, W - s, H - s), r: m.inner(r))
    let dot = disc(P(x: W - s - m.dotGap - m.dot / 2 - 0.12 * r, y: s + m.dotGap + m.dot / 2 + 0.12 * r), m.dot)
    return assemble(outer: Shape(pts: rect(0, 0, W, H), r: r), holes: [hole], details: [dot])
}

/// Half open (book), seen from the front: the two halves fold INWARD toward the viewer, so the spine is farther
/// away and the top and bottom edges dip toward it (a shallow V at the middle of each). Portrait like the open
/// pose, a little narrower because the halves turn away; punch-hole top right.
func bookPose(_ m: Metrics) -> Glyph {
    let r = m.v(10, 11.5, 15), s = m.s
    let W = m.v(80, 84, 101), H = m.v(85.2, 89.8, 108.2)
    let D = m.v(8.5, 9, 10.5), mid = W / 2, rv = m.v(2, 2.5, 3)
    let pts = [P(x: 0, y: 0), P(x: mid, y: D), P(x: W, y: 0), P(x: W, y: H), P(x: mid, y: H - D), P(x: 0, y: H)]
    let outer = Shape(pts: pts, rs: [r, rv, r, r, rv, r])
    let hole = Shape(pts: inset(pts, by: s), rs: [m.inner(r), rv + 0.6 * s, m.inner(r), m.inner(r), rv + 0.6 * s, m.inner(r)])
    let dx = W - s - m.dotGap - m.dot / 2 - 0.12 * r
    let edge = D * (W - dx) / mid
    let dot = disc(P(x: dx, y: edge + s + m.dotGap + m.dot / 2 + 0.12 * r), m.dot)
    return assemble(outer: outer, holes: [hole], details: [dot])
}

/// Laptop (tabletop), seen from the front: landscape. The upper half stands upright (straight sides, round top
/// corners), bends at a crisp knee about two thirds down and the lower half lies toward the viewer, flaring a
/// little wider. Punch-hole top left, where the camera lands when the device turns for this pose.
func laptopPose(_ m: Metrics) -> Glyph {
    let Wu = m.v(98, 103, 122), H = m.v(70, 74, 89), K = m.v(44, 46.5, 56), flare = m.v(11, 12, 14), s = m.s
    let top = m.v(13, 14.5, 19), knee = m.v(3, 3.5, 5), foot = m.v(6, 7, 11)
    let pts = [P(x: 0, y: 0), P(x: Wu, y: 0), P(x: Wu, y: K), P(x: Wu + flare, y: H), P(x: -flare, y: H), P(x: 0, y: K)]
    let outer = Shape(pts: pts, rs: [top, top, knee, foot, foot, knee])
    let hole = Shape(pts: inset(pts, by: s), rs: [m.inner(top), m.inner(top), knee + 0.5 * s, m.inner(foot), m.inner(foot), knee + 0.5 * s])
    let dot = disc(P(x: s + m.dotGap + m.dot / 2 + 0.12 * top, y: s + m.dotGap + m.dot / 2 + 0.12 * top), m.dot)
    return assemble(outer: outer, holes: [hole], details: [dot])
}

let poses: [(name: String, build: (Metrics) -> Glyph)] = [
    ("fold.closed", closedPose),
    ("fold.laptop", laptopPose),
    ("fold.book", bookPose),
    ("fold.open", openPose),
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
    <!--trail.\(name): original Trail drawing generated by scripts/generate-fold-symbols.swift (Ultralight, Regular, Black)-->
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
let next = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
// Extra catalogs to keep in sync (for example a design mock), colon-separated, relative to the
// repository root: TRAIL_EXTRA_SYMBOL_CATALOGS=path/to/Symbols.xcassets
let extraCatalogs = (ProcessInfo.processInfo.environment["TRAIL_EXTRA_SYMBOL_CATALOGS"] ?? "")
    .split(separator: ":").map { (next).appending(path: String($0)).standardized }
let catalogs = [
    next.appending(path: "Sources/Client/TrailMirror/Resources/Symbols.xcassets"),
] + extraCatalogs
for catalog in catalogs {
    try! FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
    if !FileManager.default.fileExists(atPath: catalog.appending(path: "Contents.json").path) {
        try! (#"{ "info" : { "author" : "xcode", "version" : 1 } }"# + "\n")
            .write(to: catalog.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
    }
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
}
