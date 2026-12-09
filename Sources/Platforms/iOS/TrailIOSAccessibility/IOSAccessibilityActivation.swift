import Foundation
import TrailRuntime

/// The pure rules for turning an element's activation point into a tap point. Shared by the
/// simulator and the physical-device providers.
public enum IOSAccessibilityActivation {
    /// The point to tap, normalized to the viewport, or `nil` when there is no honest one.
    public static func normalizedPoint(
        activation: ScreenPoint?,
        frame: ScreenRect?,
        in geometry: ScreenGeometry
    ) -> NormalizedPoint? {
        guard let activation else { return nil }
        let viewport = geometry.viewportInScreenPoints
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        // An element scrolled out of view reports an activation point of (0, 0) — inside the
        // viewport, and the top-left corner of the screen. Measured in Settings on a
        // row with frame y 1084 in an 874-tall viewport. Its frame is the honest witness: an
        // element whose frame does not meet the viewport is not on screen, whatever point it
        // claims.
        if let frame {
            let meetsViewport = frame.x < viewport.x + viewport.width
                && frame.x + frame.width > viewport.x
                && frame.y < viewport.y + viewport.height
                && frame.y + frame.height > viewport.y
            guard meetsViewport else { return nil }
        }
        let x = (activation.x - viewport.x) / viewport.width
        let y = (activation.y - viewport.y) / viewport.height
        guard (0 ... 1).contains(x), (0 ... 1).contains(y) else { return nil }
        return try? NormalizedPoint(x: x, y: y)
    }

    /// Where an activation point falls relative to the viewport, normalized, for a refusal that
    /// says where the element is. `nil` when there is no activation point at all.
    public static func normalizedPosition(
        activation: ScreenPoint?,
        in geometry: ScreenGeometry
    ) -> (x: Double, y: Double)? {
        guard let activation else { return nil }
        let viewport = geometry.viewportInScreenPoints
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        return (
            (activation.x - viewport.x) / viewport.width,
            (activation.y - viewport.y) / viewport.height
        )
    }
}
