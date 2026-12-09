// Generates monochrome SF Symbol templates for the coding agents Trail integrates with:
//   trail.agent.claude · trail.agent.codex · trail.agent.cursor
//
//   swift Apps/TrailDesktop/Scripts/generate-agent-symbols.swift
//
// Source SVGs: @lobehub/icons-static-svg@1.106.0 (MIT License, https://github.com/lobehub/lobe-icons)
//   - icons/claude.svg (Anthropic Claude spark)
//   - icons/openai.svg (OpenAI / Codex blossom)
//   - icons/cursor.svg (Cursor cube mark)
//
// Writes the Regular-M template into Apps/TrailDesktop/Resources/Symbols.xcassets (and any catalog in
// TRAIL_EXTRA_SYMBOL_CATALOGS). Paths are converted to
// CoreGraphics and normalized with `.evenOdd` so cutouts (OpenAI petals, Cursor cube) render with
// clean non-zero winding and zero seams.
import CoreGraphics
import Foundation

struct AgentSymbolSpec {
    let name: String
    let sourceLabel: String
    let pathData: String
    /// Optical ink height in template units (point size 100), tuned beside Apple's `terminal`.
    let glyphHeight: CGFloat
    /// Drop below Baseline-M (y = 1126), so circular/square marks sit optically centered on the line.
    let drop: CGFloat
}

let specs: [AgentSymbolSpec] = [
    AgentSymbolSpec(
        name: "trail.agent.claude",
        sourceLabel: "@lobehub/icons-static-svg@1.106.0 icons/claude.svg (MIT)",
        pathData: "M4.709 15.955l4.72-2.647.08-.23-.08-.128H9.2l-.79-.048-2.698-.073-2.339-.097-2.266-.122-.571-.121L0 11.784l.055-.352.48-.321.686.06 1.52.103 2.278.158 1.652.097 2.449.255h.389l.055-.157-.134-.098-.103-.097-2.358-1.596-2.552-1.688-1.336-.972-.724-.491-.364-.462-.158-1.008.656-.722.881.06.225.061.893.686 1.908 1.476 2.491 1.833.365.304.145-.103.019-.073-.164-.274-1.355-2.446-1.446-2.49-.644-1.032-.17-.619a2.97 2.97 0 01-.104-.729L6.283.134 6.696 0l.996.134.42.364.62 1.414 1.002 2.229 1.555 3.03.456.898.243.832.091.255h.158V9.01l.128-1.706.237-2.095.23-2.695.08-.76.376-.91.747-.492.584.28.48.685-.067.444-.286 1.851-.559 2.903-.364 1.942h.212l.243-.242.985-1.306 1.652-2.064.73-.82.85-.904.547-.431h1.033l.76 1.129-.34 1.166-1.064 1.347-.881 1.142-1.264 1.7-.79 1.36.073.11.188-.02 2.856-.606 1.543-.28 1.841-.315.833.388.091.395-.328.807-1.969.486-2.309.462-3.439.813-.042.03.049.061 1.549.146.662.036h1.622l3.02.225.79.522.474.638-.079.485-1.215.62-1.64-.389-3.829-.91-1.312-.329h-.182v.11l1.093 1.068 2.006 1.81 2.509 2.33.127.578-.322.455-.34-.049-2.205-1.657-.851-.747-1.926-1.62h-.128v.17l.444.649 2.345 3.521.122 1.08-.17.353-.608.213-.668-.122-1.374-1.925-1.415-2.167-1.143-1.943-.14.08-.674 7.254-.316.37-.729.28-.607-.461-.322-.747.322-1.476.389-1.924.315-1.53.286-1.9.17-.632-.012-.042-.14.018-1.434 1.967-2.18 2.945-1.726 1.845-.414.164-.717-.37.067-.662.401-.589 2.388-3.036 1.44-1.882.93-1.086-.006-.158h-.055L4.132 18.56l-1.13.146-.487-.456.061-.746.231-.243 1.908-1.312-.006.006z",
        glyphHeight: 96,
        drop: 13
    ),
    AgentSymbolSpec(
        name: "trail.agent.codex",
        sourceLabel: "@lobehub/icons-static-svg@1.106.0 icons/openai.svg (MIT)",
        pathData: "M9.205 8.658v-2.26c0-.19.072-.333.238-.428l4.543-2.616c.619-.357 1.356-.523 2.117-.523 2.854 0 4.662 2.212 4.662 4.566 0 .167 0 .357-.024.547l-4.71-2.759a.797.797 0 00-.856 0l-5.97 3.473zm10.609 8.8V12.06c0-.333-.143-.57-.429-.737l-5.97-3.473 1.95-1.118a.433.433 0 01.476 0l4.543 2.617c1.309.76 2.189 2.378 2.189 3.948 0 1.808-1.07 3.473-2.76 4.163zM7.802 12.703l-1.95-1.142c-.167-.095-.239-.238-.239-.428V5.899c0-2.545 1.95-4.472 4.591-4.472 1 0 1.927.333 2.712.928L8.23 5.067c-.285.166-.428.404-.428.737v6.898zM12 15.128l-2.795-1.57v-3.33L12 8.658l2.795 1.57v3.33L12 15.128zm1.796 7.23c-1 0-1.927-.332-2.712-.927l4.686-2.712c.285-.166.428-.404.428-.737v-6.898l1.974 1.142c.167.095.238.238.238.428v5.233c0 2.545-1.974 4.472-4.614 4.472zm-5.637-5.303l-4.544-2.617c-1.308-.761-2.188-2.378-2.188-3.948A4.482 4.482 0 014.21 6.327v5.423c0 .333.143.571.428.738l5.947 3.449-1.95 1.118a.432.432 0 01-.476 0zm-.262 3.9c-2.688 0-4.662-2.021-4.662-4.519 0-.19.024-.38.047-.57l4.686 2.71c.286.167.571.167.856 0l5.97-3.448v2.26c0 .19-.07.333-.237.428l-4.543 2.616c-.619.357-1.356.523-2.117.523zm5.899 2.83a5.947 5.947 0 005.827-4.756C22.287 18.339 24 15.84 24 13.296c0-1.665-.713-3.282-1.998-4.448.119-.5.19-.999.19-1.498 0-3.401-2.759-5.947-5.946-5.947-.642 0-1.26.095-1.88.31A5.962 5.962 0 0010.205 0a5.947 5.947 0 00-5.827 4.757C1.713 5.447 0 7.945 0 10.49c0 1.666.713 3.283 1.998 4.448-.119.5-.19 1-.19 1.499 0 3.401 2.759 5.946 5.946 5.946.642 0 1.26-.095 1.88-.309a5.96 5.96 0 004.162 1.713z",
        glyphHeight: 96,
        drop: 13
    ),
    AgentSymbolSpec(
        name: "trail.agent.cursor",
        sourceLabel: "@lobehub/icons-static-svg@1.106.0 icons/cursor.svg (MIT)",
        pathData: "M22.106 5.68L12.5.135a.998.998 0 00-.998 0L1.893 5.68a.84.84 0 00-.419.726v11.186c0 .3.16.577.42.727l9.607 5.547a.999.999 0 00.998 0l9.608-5.547a.84.84 0 00.42-.727V6.407a.84.84 0 00-.42-.726zm-.603 1.176L12.228 22.92c-.063.108-.228.064-.228-.061V12.34a.59.59 0 00-.295-.51l-9.11-5.26c-.107-.062-.063-.228.062-.228h18.55c.264 0 .428.286.296.514z",
        glyphHeight: 96,
        drop: 13
    ),
]

/// Parses SVG path `d` covering M/m, L/l, H/h, V/v, C/c, A/a, Z/z (including compact numbers and
/// unseparated arc flags). Scales up to a 1024-unit workspace before boolean normalization so
/// CoreGraphics tolerances remain razor sharp.
final class SVGPathParser {
    private let chars: [Character]
    private var idx = 0

    init(_ d: String) {
        self.chars = Array(d)
    }

    private func skipSeparators() {
        while idx < chars.count && (chars[idx] == " " || chars[idx] == "\t" || chars[idx] == "\n" || chars[idx] == "\r" || chars[idx] == ",") {
            idx += 1
        }
    }

    private func peekIsCommand() -> Bool {
        skipSeparators()
        guard idx < chars.count else { return false }
        return chars[idx].isLetter
    }

    private func readNumber() -> CGFloat {
        skipSeparators()
        var s = ""
        if idx < chars.count && (chars[idx] == "+" || chars[idx] == "-") {
            s.append(chars[idx]); idx += 1
        }
        var seenDot = false
        while idx < chars.count {
            let c = chars[idx]
            if c.isNumber {
                s.append(c); idx += 1
            } else if c == "." && !seenDot {
                seenDot = true; s.append(c); idx += 1
            } else if (c == "e" || c == "E") && !s.isEmpty {
                s.append(c); idx += 1
                if idx < chars.count && (chars[idx] == "+" || chars[idx] == "-") {
                    s.append(chars[idx]); idx += 1
                }
            } else {
                break
            }
        }
        guard let value = Double(s) else {
            fatalError("Failed to parse SVG number at index \(idx): '\(s)'")
        }
        return CGFloat(value)
    }

    private func readFlag() -> Bool {
        skipSeparators()
        guard idx < chars.count && (chars[idx] == "0" || chars[idx] == "1") else {
            fatalError("Expected SVG arc flag at index \(idx)")
        }
        let flag = chars[idx] == "1"
        idx += 1
        return flag
    }

    func parse(scale: CGFloat) -> CGPath {
        let path = CGMutablePath()
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var command: Character = "M"

        while true {
            skipSeparators()
            if idx >= chars.count { break }
            if chars[idx].isLetter {
                command = chars[idx]
                idx += 1
            }

            switch command {
            case "M":
                current = CGPoint(x: readNumber() * scale, y: readNumber() * scale)
                subpathStart = current
                path.move(to: current)
                command = "L"
            case "m":
                current = CGPoint(x: current.x + readNumber() * scale, y: current.y + readNumber() * scale)
                subpathStart = current
                path.move(to: current)
                command = "l"
            case "L":
                current = CGPoint(x: readNumber() * scale, y: readNumber() * scale)
                path.addLine(to: current)
            case "l":
                current = CGPoint(x: current.x + readNumber() * scale, y: current.y + readNumber() * scale)
                path.addLine(to: current)
            case "H":
                current.x = readNumber() * scale
                path.addLine(to: current)
            case "h":
                current.x += readNumber() * scale
                path.addLine(to: current)
            case "V":
                current.y = readNumber() * scale
                path.addLine(to: current)
            case "v":
                current.y += readNumber() * scale
                path.addLine(to: current)
            case "C":
                let c1 = CGPoint(x: readNumber() * scale, y: readNumber() * scale)
                let c2 = CGPoint(x: readNumber() * scale, y: readNumber() * scale)
                current = CGPoint(x: readNumber() * scale, y: readNumber() * scale)
                path.addCurve(to: current, control1: c1, control2: c2)
            case "c":
                let c1 = CGPoint(x: current.x + readNumber() * scale, y: current.y + readNumber() * scale)
                let c2 = CGPoint(x: current.x + readNumber() * scale, y: current.y + readNumber() * scale)
                current = CGPoint(x: current.x + readNumber() * scale, y: current.y + readNumber() * scale)
                path.addCurve(to: current, control1: c1, control2: c2)
            case "A", "a":
                let rx = abs(readNumber() * scale)
                let ry = abs(readNumber() * scale)
                let rotation = readNumber()
                let largeArc = readFlag()
                let sweep = readFlag()
                let end: CGPoint = command == "A"
                    ? CGPoint(x: readNumber() * scale, y: readNumber() * scale)
                    : CGPoint(x: current.x + readNumber() * scale, y: current.y + readNumber() * scale)
                addSVGArc(to: path, from: current, to: end, rx: rx, ry: ry,
                          xAxisRotationDeg: rotation, largeArc: largeArc, sweep: sweep)
                current = end
            case "Z", "z":
                path.closeSubpath()
                current = subpathStart
            default:
                fatalError("Unsupported SVG command '\(command)'")
            }
        }
        return path
    }
}

/// W3C SVG 1.1 F.6.5/F.6.6 endpoint-to-center elliptical arc conversion into cubic Beziers.
func addSVGArc(
    to path: CGMutablePath,
    from p1: CGPoint,
    to p2: CGPoint,
    rx inRx: CGFloat,
    ry inRy: CGFloat,
    xAxisRotationDeg: CGFloat,
    largeArc: Bool,
    sweep: Bool
) {
    if p1 == p2 { return }
    if inRx == 0 || inRy == 0 {
        path.addLine(to: p2)
        return
    }
    let phi = xAxisRotationDeg * .pi / 180
    let cosPhi = cos(phi), sinPhi = sin(phi)

    let dx2 = (p1.x - p2.x) / 2
    let dy2 = (p1.y - p2.y) / 2
    let x1p = cosPhi * dx2 + sinPhi * dy2
    let y1p = -sinPhi * dx2 + cosPhi * dy2

    var rx = inRx, ry = inRy
    let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
    if lambda > 1 {
        let s = sqrt(lambda)
        rx *= s; ry *= s
    }

    let rx2 = rx * rx, ry2 = ry * ry
    let x1p2 = x1p * x1p, y1p2 = y1p * y1p
    let num = max(0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2)
    let den = rx2 * y1p2 + ry2 * x1p2
    let coef = (largeArc == sweep ? -1.0 : 1.0) * sqrt(num / den)
    let cxp = coef * (rx * y1p / ry)
    let cyp = coef * (-ry * x1p / rx)

    let cx = cosPhi * cxp - sinPhi * cyp + (p1.x + p2.x) / 2
    let cy = sinPhi * cxp + cosPhi * cyp + (p1.y + p2.y) / 2

    func angle(ux: CGFloat, uy: CGFloat, vx: CGFloat, vy: CGFloat) -> CGFloat {
        let dot = ux * vx + uy * vy
        let len = sqrt(ux * ux + uy * uy) * sqrt(vx * vx + vy * vy)
        let cosA = max(-1, min(1, dot / len))
        let sign: CGFloat = (ux * vy - uy * vx) < 0 ? -1 : 1
        return sign * acos(cosA)
    }

    let theta1 = angle(ux: 1, uy: 0, vx: (x1p - cxp) / rx, vy: (y1p - cyp) / ry)
    var dTheta = angle(
        ux: (x1p - cxp) / rx, uy: (y1p - cyp) / ry,
        vx: (-x1p - cxp) / rx, vy: (-y1p - cyp) / ry
    )
    if !sweep && dTheta > 0 { dTheta -= 2 * .pi }
    if sweep && dTheta < 0 { dTheta += 2 * .pi }

    let segments = max(1, Int(ceil(abs(dTheta) / (.pi / 2))))
    let delta = dTheta / CGFloat(segments)
    let alpha = (4.0 / 3.0) * tan(delta / 4.0)

    func mapPoint(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: cosPhi * x * rx - sinPhi * y * ry + cx,
                y: sinPhi * x * rx + cosPhi * y * ry + cy)
    }

    var t = theta1
    for _ in 0 ..< segments {
        let tNext = t + delta
        let cosT = cos(t), sinT = sin(t)
        let cosN = cos(tNext), sinN = sin(tNext)
        let c1 = mapPoint(cosT - alpha * sinT, sinT + alpha * cosT)
        let c2 = mapPoint(cosN + alpha * sinN, sinN - alpha * cosN)
        let end = mapPoint(cosN, sinN)
        path.addCurve(to: end, control1: c1, control2: c2)
        t = tNext
    }
}

func generateTemplate(for spec: AgentSymbolSpec) -> String {
    let raw = SVGPathParser(spec.pathData).parse(scale: 40) // 24x24 -> 960x960 workspace
    let normalized = raw.normalized(using: .evenOdd)
    let box = normalized.boundingBoxOfPath
    let scale = spec.glyphHeight / max(box.width, box.height)
    let placedHeight = box.height * scale
    let placedWidth = box.width * scale
    let originX: CGFloat = 1392
    // Align vertically centered inside the glyphHeight box resting at baseline + drop.
    let topY = (1126 + spec.drop) - spec.glyphHeight + (spec.glyphHeight - placedHeight) / 2
    var t = CGAffineTransform(translationX: originX, y: topY)
        .scaledBy(x: scale, y: scale)
        .translatedBy(x: -box.minX, y: -box.minY)
    let placed = normalized.copy(using: &t)!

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

    let margin: CGFloat = 3
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
    <!--\(spec.name) generated from \(spec.sourceLabel)-->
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
    <line id="right-margin-Regular-M" x1="\(originX + placedWidth + margin)" x2="\(originX + placedWidth + margin)" y1="1030.79" y2="1150.12" stroke="#00AEEF" stroke-width="0.5"/>
    </g>
    <g id="Symbols"><g id="Regular-M"><path d="\(d)"/></g></g>
    </svg>
    """
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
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
    for spec in specs {
        let set = catalog.appending(path: "\(spec.name).symbolset")
        try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
        try! generateTemplate(for: spec).write(to: set.appending(path: "\(spec.name).svg"), atomically: true, encoding: .utf8)
        let contents = #"{ "info" : { "author" : "xcode", "version" : 1 }, "symbols" : [ { "filename" : "NAME.svg", "idiom" : "universal" } ] }"#
        try! contents.replacingOccurrences(of: "NAME", with: spec.name).appending("\n")
            .write(to: set.appending(path: "Contents.json"), atomically: true, encoding: .utf8)
    }
    print("Wrote \(specs.count) symbols to \(catalog.path)")
}
