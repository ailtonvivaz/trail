import AppKit
import SwiftUI
import TrailAppUI

/// The pointer over the mirror's screen: the touch pointer's picture (`TouchPointerPicture`), the
/// ring `TouchTrail` draws under the finger, as the system cursor. The window server draws the
/// cursor with the mouse, so the touch sits exactly where the click lands with no frame of lag;
/// the mirror only draws the trail behind it. On the 3D screen it is drawn through the screen's
/// projection under the pointer, so it flattens and leans with it.
@MainActor
enum MirrorTouchPointer {
    /// `shape` takes a circle of diameter 1 to the ring in view points, y down.
    static func style(shape: CGAffineTransform, pressed: Bool) -> PointerStyle {
        .image(image(shape: shape, pressed: pressed), hotSpot: .center)
    }

    private struct Key: Hashable {
        let a: Int, b: Int, c: Int, d: Int
        let pressed: Bool
    }

    private static var images: [Key: Image] = [:]

    private static func image(shape: CGAffineTransform, pressed: Bool) -> Image {
        // A quarter point is finer than the eye tells apart on a cursor.
        func quantized(_ value: CGFloat) -> Int { Int((value * 4).rounded()) }
        let key = Key(a: quantized(shape.a), b: quantized(shape.b), c: quantized(shape.c), d: quantized(shape.d), pressed: pressed)
        if let cached = images[key] { return cached }
        // The 3D projection changes with every pose and turn: keep the cache bounded.
        if images.count > 256 { images.removeAll() }
        // Drawn when the cursor renders, so it follows the accent color as it changes.
        let picture = NSImage(size: TouchPointerPicture.size(shape: shape), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            TouchPointerPicture.draw(
                in: context,
                rect: rect,
                shape: shape,
                pressed: pressed,
                color: NSColor.controlAccentColor.cgColor
            )
            return true
        }
        let image = Image(nsImage: picture)
        images[key] = image
        return image
    }
}
