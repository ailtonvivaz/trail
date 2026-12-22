import AppKit

extension MenuBarPresentation.Icon {
    /// Point size of the symbol in the menu bar.
    static let pointSize: CGFloat = 16

    /// The symbol at `pointSize`, as the pulse view shows it.
    var symbolImage: NSImage? {
        NSImage(named: symbolName)?
            .withSymbolConfiguration(.init(pointSize: Self.pointSize, weight: .regular))
    }

    /// The symbol drawn centered into a template image as tall as the bar, so the status button
    /// never has to fit the symbol's own alignment rect.
    func barImage(thickness: CGFloat = NSStatusBar.system.thickness) -> NSImage? {
        guard let symbol = symbolImage else { return nil }
        let size = NSSize(width: symbol.size.width, height: thickness)
        let image = NSImage(size: size, flipped: false) { _ in
            symbol.draw(in: NSRect(
                x: 0, y: (thickness - symbol.size.height) / 2,
                width: symbol.size.width, height: symbol.size.height
            ))
            return true
        }
        image.isTemplate = true
        return image
    }
}
