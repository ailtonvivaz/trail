// Draws Trail's compiled icons the way macOS does, without a window. In every command an icon is one of ours (`usb`) or a system
// symbol with `sf:` (`sf:ellipsis`).
//   render preview <bundle> <out.png> <SF Symbol> <neighbor,neighbor…> <icon>…
//   render sheet   <bundle> <out.png> <points> <columns> <icon>…            numbered, without names
//   render measure <bundle> <SF Symbol>=<icon>…                             size of ours against Apple's
import AppKit

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count > 2, let bundle = Bundle(path: arguments[1]) else { print("usage: see the top of render.swift"); exit(2) }

func image(_ name: String, _ points: CGFloat, _ weight: NSFont.Weight = .regular, _ mode: NSImage.SymbolConfiguration = .preferringMonochrome()) -> NSImage {
    let found = name.hasPrefix("sf:")
        ? NSImage(systemSymbolName: String(name.dropFirst(3)), accessibilityDescription: nil)
        : bundle.image(forResource: "trail.\(name)")
    guard let result = found?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: points, weight: weight).applying(mode)) else {
        print("missing: \(name). For an icon marked data-system, use the SF Symbol: sf:<name>")
        exit(1)
    }
    return result
}

/// Everything is drawn in light mode: semantic colors would otherwise follow the Mac's.
func bitmap(_ size: NSSize, scale: CGFloat = 2, _ content: () -> Void) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance(content)
    NSGraphicsContext.current!.flushGraphics()
    return rep
}

func save(_ rep: NSBitmapImageRep, to path: String) {
    do { try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: path)) } catch { print("cannot write \(path): \(error)"); exit(1) }
    print(path)
}

func text(_ string: String, _ x: CGFloat, _ y: CGFloat) {
    string.draw(at: NSPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.darkGray])
}

/// Draws centered on (x, y). A tint paints the one color mode; without it the symbol keeps its own colors.
func draw(_ icon: NSImage, _ x: CGFloat, _ y: CGFloat, tint: NSColor? = .black) {
    let size = icon.size
    let shown = tint.map { color in
        NSImage(size: size, flipped: false) { rect in
            icon.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    } ?? icon
    shown.draw(in: NSRect(x: x - size.width / 2, y: y - size.height / 2, width: size.width, height: size.height))
}

func preview(_ out: String, native: String, neighbors: [String], names: [String]) {
    let row: CGFloat = 120, head: CGFloat = 26, size = NSSize(width: 1180, height: head + row * CGFloat(names.count))
    save(bitmap(size) {
        NSColor.white.set()
        NSRect(origin: .zero, size: size).fill()
        for (title, x) in [("large", 40), ("SF Symbol · ours", 140), ("in the bar, 16 pt", 270), ("thin, regular, semibold, bold", 610), ("hierarchical, palette, multicolor", 870)] as [(String, CGFloat)] {
            text(title, x, size.height - 20)
        }
        for (index, name) in names.enumerated() {
            let y = size.height - head - row * (CGFloat(index) + 0.5)
            text(name, 20, y - row / 2 + 4)
            draw(image(name, 56), 70, y + 6)
            draw(image("sf:" + native, 24), 160, y)
            draw(image(name, 24), 205, y)
            var bar = neighbors
            bar.insert(name, at: neighbors.count / 2)
            for dark in [false, true] {
                let frame = NSRect(x: 270, y: y + (dark ? -46 : 6), width: 300, height: 40)
                NSColor(white: dark ? 0.13 : 0.95, alpha: 1).set()
                NSBezierPath(roundedRect: frame, xRadius: 10, yRadius: 10).fill()
                for (place, icon) in bar.enumerated() { draw(image(icon, 16), frame.minX + 26 + CGFloat(place) * 36, frame.midY, tint: dark ? .white : .black) }
            }
            for (place, weight) in [NSFont.Weight.thin, .regular, .semibold, .bold].enumerated() { draw(image(name, 26, weight), 630 + CGFloat(place) * 52, y) }
            let modes: [NSImage.SymbolConfiguration] = [
                .init(hierarchicalColor: .black), .init(paletteColors: [.black, .systemOrange, .systemOrange.withAlphaComponent(0.3)]), .preferringMulticolor()]
            for (place, mode) in modes.enumerated() { draw(image(name, 30, .regular, mode), 890 + CGFloat(place) * 60, y, tint: nil) }
        }
    }, to: out)
}

func sheet(_ out: String, points: CGFloat, columns: Int, names: [String]) {
    let cell = max(points * 1.7, 64), label: CGFloat = 14, rows = (names.count + columns - 1) / columns
    let size = NSSize(width: cell * CGFloat(columns), height: (cell + label) * CGFloat(rows))
    save(bitmap(size) {
        NSColor.white.set()
        NSRect(origin: .zero, size: size).fill()
        for (index, name) in names.enumerated() {
            let x = CGFloat(index % columns) * cell, y = size.height - CGFloat(index / columns + 1) * (cell + label)
            draw(image(name, points), x + cell / 2, y + label + cell / 2)
            text(String(index + 1), x + 3, y + 2)
        }
    }, to: out)
}

/// Width and height of what is really painted, at 100 pt.
func ink(_ name: String) -> NSSize {
    let side = 400, icon = image(name, 100)
    let rep = bitmap(NSSize(width: side, height: side), scale: 1) { draw(icon, CGFloat(side) / 2, CGFloat(side) / 2) }
    var box = CGRect.null
    for y in 0..<side {
        for x in 0..<side where rep.bitmapData![y * rep.bytesPerRow + x * 4 + 3] > 76 { box = box.union(CGRect(x: x, y: y, width: 1, height: 1)) }
    }
    return box.size
}

func measure(_ pairs: [String]) {
    for pair in pairs {
        let sides = pair.split(separator: "=", maxSplits: 1).map(String.init)
        guard sides.count == 2 else { print("expected <SF Symbol>=<icon>, found \(pair)"); exit(2) }
        let native = ink("sf:" + sides[0]), ours = ink(sides[1])
        let longest = 100 * max(ours.width, ours.height) / max(native.width, native.height)
        print("\(sides[1]): \(Int(ours.width))×\(Int(ours.height)), \(sides[0]): \(Int(native.width))×\(Int(native.height)), longest side \(Int(longest.rounded()))%")
    }
}

switch arguments[0] {
case "preview" where arguments.count > 5:
    preview(arguments[2], native: arguments[3], neighbors: arguments[4].split(separator: ",").map(String.init), names: Array(arguments[5...]))
case "sheet" where arguments.count > 5:
    guard let points = Double(arguments[3]), let columns = Int(arguments[4]), columns > 0 else { print("points and columns are numbers"); exit(2) }
    sheet(arguments[2], points: points, columns: columns, names: Array(arguments[5...]))
case "measure": measure(Array(arguments[2...]))
default: print("usage: see the top of render.swift"); exit(2)
}
