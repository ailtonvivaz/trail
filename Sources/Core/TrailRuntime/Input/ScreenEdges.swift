/// Screen edges a contact begins on. SpringBoard takes the system edge gestures (Home, App Switcher, Control
/// Center, Notification Center) only from a contact marked with its edge: an unmarked touch at the bottom edge
/// reaches the app instead. One rule for every iOS target (Simulator and physical iPhone), so a drag that starts
/// at the edge behaves the same on both.
public struct ScreenEdges: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    public static let bottom = ScreenEdges(rawValue: 1 << 0)
    public static let left = ScreenEdges(rawValue: 1 << 1)
    public static let right = ScreenEdges(rawValue: 1 << 2)
    public static let top = ScreenEdges(rawValue: 1 << 3)

    /// How close to an edge, in normalized screen units of the panel's native (portrait) space, a contact counts
    /// as starting on it.
    public static let margin = 0.02

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// The edges of a contact beginning at (`x`, `y`), normalized in the panel's native space.
    public init(startingAtX x: Double, y: Double) {
        var edges: ScreenEdges = []
        if y >= 1 - Self.margin { edges.insert(.bottom) }
        if y <= Self.margin { edges.insert(.top) }
        if x <= Self.margin { edges.insert(.left) }
        if x >= 1 - Self.margin { edges.insert(.right) }
        self = edges
    }

    public init(startingAt point: NormalizedPoint) {
        self.init(startingAtX: point.x, y: point.y)
    }
}
