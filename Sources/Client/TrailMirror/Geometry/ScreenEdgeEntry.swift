import CoreGraphics

/// A touch that comes down off the device's screen (on its frame) and slides onto it starts where it
/// crossed the screen's edge, not at the first event inside: a fast drag lands well past the edge,
/// and the guest recognizes an edge swipe (Home, Notification Center, Control Center, Back) only from
/// a touch that begins on it. Shared by Trail Desktop's pointer and Trail Remote's fingers.
public enum ScreenEdgeEntry {
    /// The device point where the segment from `outside` (off the screen) to `inside` crosses onto
    /// the screen, or nil while `inside` is still off it. `devicePoint` maps a view point to the
    /// device's normalized point, nil off the screen.
    public static func point(
        from outside: CGPoint,
        to inside: CGPoint,
        devicePoint: (CGPoint) -> CGPoint?
    ) -> CGPoint? {
        guard var entry = devicePoint(inside) else { return nil }
        var off = outside
        var on = inside
        // Halving to a fraction of a point: the edge is where the hit test says it is, in 2D and on
        // the 3D model alike, and the touch begins just inside it.
        while hypot(on.x - off.x, on.y - off.y) > 0.25 {
            let middle = CGPoint(x: (off.x + on.x) / 2, y: (off.y + on.y) / 2)
            if let point = devicePoint(middle) {
                on = middle
                entry = point
            } else {
                off = middle
            }
        }
        return entry
    }
}
