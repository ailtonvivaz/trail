// Generates Trail's menu bar symbol, an SF Symbol template drawn from the app icon's signpost.
//
//   swift Apps/TrailDesktop/Scripts/generate-trail-symbol.swift
//
// Reads the plates from Resources/AppIcon.icon/Assets/signpost-arrow-{left,right}.svg (placed as
// icon.json places them on the 1024 canvas) and writes trail.signpost (outline, inner stroke: same
// silhouette as the fill) and trail.signpost.fill into the app's Symbols.xcassets and the
// inspector mock's; trail.signpost.badge.exclamationmark adds the failure badge. The shapes are joined with CoreGraphics boolean ops: overlapping paths render
// as seams in a symbol. Only the Regular-M glyph: the menu bar draws one weight.
import CoreGraphics
import Foundation

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let assets = root.appending(path: "Resources/AppIcon.icon/Assets")
func plate(_ name: String) -> String {
    let svg = try! String(contentsOf: assets.appending(path: name), encoding: .utf8)
    let range = svg.range(of: #"d="([^"]+)""#, options: .regularExpression)!
    return String(svg[range].dropFirst(3).dropLast())
}
let LEFT = plate("signpost-arrow-left.svg")
let RIGHT = plate("signpost-arrow-right.svg")

/// Absolute M/L/H/V/C/Z only (what the icon's plates use), offset into the 1024 icon canvas.
func parse(_ d: String, dx: CGFloat, dy: CGFloat) -> CGPath {
    let scanner = Scanner(string: d)
    let path = CGMutablePath()
    var current = CGPoint.zero
    var command: Character = "M"
    func number() -> CGFloat { CGFloat(scanner.scanDouble()!) }
    func point() -> CGPoint { CGPoint(x: number() + dx, y: number() + dy) }
    while !scanner.isAtEnd {
        _ = scanner.scanCharacters(from: .whitespaces.union(.init(charactersIn: ",")))
        if let c = scanner.scanCharacter(), "MLHVCZ".contains(c) { command = c } else { scanner.currentIndex = scanner.string.index(before: scanner.currentIndex) }
        switch command {
        case "M": current = point(); path.move(to: current); command = "L"
        case "L": current = point(); path.addLine(to: current)
        case "H": current.x = number() + dx; path.addLine(to: current)
        case "V": current.y = number() + dy; path.addLine(to: current)
        case "C": let a = point(), b = point(); current = point(); path.addCurve(to: current, control1: a, control2: b)
        case "Z": path.closeSubpath()
        default: fatalError("unsupported \(command)")
        }
        _ = scanner.scanCharacters(from: .whitespaces)
    }
    return path
}

/// Stroke in icon units; also the pole's width. 40 draws a 1 pt stroke at the menu bar's 16 pt
/// size, a chosen thin look: on a 1x display it falls between pixels and reads lighter there.
let line: CGFloat = 40
/// Extra room between the plates (icon units): the icon's stroke shrinks to ~1pt in the menu bar and
/// the plates merge on a 1x display.
let plateGap: CGFloat = 48
/// The pole past the plates, shorter than the icon's (128 above, 192 below): at menu bar size the
/// plates are the signpost, and a long pole only makes them smaller for the same height.
let poleTop: CGFloat = 256 - 80
let poleBottom: CGFloat = 704 + 104 + plateGap
/// Glyph height and drop below the baseline, in template units (point size 100): the ink of Apple's
/// `signpost.right.and.left` (108 tall, 18 below the baseline), so both sit the same in the menu bar.
let glyphHeight: CGFloat = 108
let drop: CGFloat = 18

func generate(_ variant: String) -> String {
    // icon.json: plates 574x192 centred, translated -160 (left, on top) and +96 (right); pole 64x768 centred.
    let topPlate = parse(LEFT, dx: 225, dy: 256)
    let bottomPlate = parse(RIGHT, dx: 225, dy: 512 + plateGap)
    let plates = topPlate.union(bottomPlate)
    let pole = CGPath(roundedRect: CGRect(x: 512 - line / 2, y: poleTop, width: line, height: poleBottom - poleTop),
                      cornerWidth: line / 2, cornerHeight: line / 2, transform: nil)
    let signpost: CGPath
    if variant == "fill" {
        signpost = plates.union(pole).normalized()
    } else {
        // Inner stroke: the outline keeps the plates' silhouette (the fill's), so the gap between
        // them stays; the band is the plates cut by a stroke twice as wide, centred on their edge.
        let band = plates.copy(strokingWithWidth: line * 2, lineCap: .round, lineJoin: .round, miterLimit: 10)
            .intersection(plates)
        signpost = band.union(pole.subtracting(plates)).normalized()
    }
    var glyph = signpost
    if variant == "badge" {
        // Failure: a filled disc with the exclamation mark knocked out, top right, the signpost
        // cleared around it so the two never touch.
        let center = CGPoint(x: 770, y: 230)
        let radius: CGFloat = 170
        let clearance: CGFloat = 48
        let disc = CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2), transform: nil)
        let cleared = CGPath(ellipseIn: CGRect(x: center.x - radius - clearance, y: center.y - radius - clearance,
                                               width: (radius + clearance) * 2, height: (radius + clearance) * 2), transform: nil)
        let barWidth: CGFloat = 64
        let bar = CGPath(roundedRect: CGRect(x: center.x - barWidth / 2, y: center.y - 115, width: barWidth, height: 140),
                         cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil)
        let dot = CGPath(ellipseIn: CGRect(x: center.x - 38, y: center.y + 50, width: 76, height: 76), transform: nil)
        glyph = signpost.subtracting(cleared).union(disc.subtracting(bar.union(dot))).normalized()
    }

    // Into the template: Regular-M, baseline at y 1126. The signpost sets the scale and the
    // baseline, so a badge sticks out of it instead of shrinking the signpost.
    let reference = signpost.boundingBoxOfPath
    let box = glyph.boundingBoxOfPath
    let scale: CGFloat = glyphHeight / reference.height
    let originX: CGFloat = 1392
    var t = CGAffineTransform(translationX: originX, y: 1126 + drop).scaledBy(x: scale, y: scale).translatedBy(x: -box.minX, y: -reference.maxY)
    let placed = glyph.copy(using: &t)!
    var d = ""
    placed.applyWithBlock { element in
        let p = element.pointee.points
        func f(_ q: CGPoint) -> String { String(format: "%.3f %.3f", q.x, q.y) }
        switch element.pointee.type {
        case .moveToPoint: d += "M\(f(p[0]))"
        case .addLineToPoint: d += "L\(f(p[0]))"
        case .addQuadCurveToPoint: d += "Q\(f(p[0])) \(f(p[1]))"
        case .addCurveToPoint: d += "C\(f(p[0])) \(f(p[1])) \(f(p[2]))"
        case .closeSubpath: d += "Z"
        @unknown default: break
        }
    }
    let width = box.width * scale
    let margin: CGFloat = 3
    let svg = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
    <!--Trail signpost (\(variant)) generated from Apps/TrailDesktop/Resources/AppIcon.icon signpost-*.svg-->
    <svg version="1.1" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="3300" height="2200">
    <!--glyph: "", point size: 100.0, template writer version: "trail-symgen 1"-->
    <g id="Notes"><rect height="2200" id="artboard" style="fill:white;opacity:1" width="3300" x="0" y="0"/></g>
    <g id="Guides">
    <line id="Baseline-S" x1="263" x2="3036" y1="696" y2="696" stroke="#27AAE1" stroke-width="0.5"/>
    <line id="Capline-S" x1="263" x2="3036" y1="625.541" y2="625.541" stroke="#27AAE1" stroke-width="0.5"/>
    <line id="Baseline-M" x1="263" x2="3036" y1="1126" y2="1126" stroke="#27AAE1" stroke-width="0.5"/>
    <line id="Capline-M" x1="263" x2="3036" y1="1055.54" y2="1055.54" stroke="#27AAE1" stroke-width="0.5"/>
    <line id="Baseline-L" x1="263" x2="3036" y1="1556" y2="1556" stroke="#27AAE1" stroke-width="0.5"/>
    <line id="Capline-L" x1="263" x2="3036" y1="1485.54" y2="1485.54" stroke="#27AAE1" stroke-width="0.5"/>
    <line id="left-margin-Regular-M" x1="\(originX - margin)" x2="\(originX - margin)" y1="1030.79" y2="1150.12" stroke="#00AEEF" stroke-width="0.5"/>
    <line id="right-margin-Regular-M" x1="\(originX + width + margin)" x2="\(originX + width + margin)" y1="1030.79" y2="1150.12" stroke="#00AEEF" stroke-width="0.5"/>
    </g>
    <g id="Symbols"><g id="Regular-M"><path d="\(d)"/></g></g>
    </svg>
    """
    return svg
}

// Extra catalogs to keep in sync (for example a design mock), colon-separated, relative to the
// repository root: TRAIL_EXTRA_SYMBOL_CATALOGS=path/to/Symbols.xcassets
let extraCatalogs = (ProcessInfo.processInfo.environment["TRAIL_EXTRA_SYMBOL_CATALOGS"] ?? "")
    .split(separator: ":").map { (root.appending(path: "../..").standardized).appending(path: String($0)).standardized }
let targets = [
    root.appending(path: "Resources/Symbols.xcassets"),
] + extraCatalogs
for catalog in targets {
    try! FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: true)
    try! #"{ "info" : { "author" : "xcode", "version" : 1 } }"#.appending("\n")
        .write(to: catalog.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
    for (variant, name) in [("outline", "trail.signpost"), ("fill", "trail.signpost.fill"), ("badge", "trail.signpost.badge.exclamationmark")] {
        let set = catalog.appending(path: "\(name).symbolset")
        try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
        try! generate(variant).write(to: set.appending(path: "\(name).svg"), atomically: true, encoding: .utf8)
        let contents = #"{ "info" : { "author" : "xcode", "version" : 1 }, "symbols" : [ { "filename" : "NAME.svg", "idiom" : "universal" } ] }"#
        try! contents.replacingOccurrences(of: "NAME", with: name).appending("\n")
            .write(to: set.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
    }
    print(catalog.path)
}
