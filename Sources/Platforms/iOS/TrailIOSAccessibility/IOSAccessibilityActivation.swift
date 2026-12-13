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
        guard var activation else { return nil }
        let viewport = geometry.viewportInScreenPoints
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        // A text field being edited also reports (0, 0), with its frame on screen (measured on
        // UIKit and React Native fields). That point is the screen corner, not the field: its
        // frame stands in, at the centre, unless the frame itself holds the corner.
        if activation.x == 0, activation.y == 0, let frame, frame.width > 0, frame.height > 0,
           frame.x > 0 || frame.y > 0,
           let centre = try? ScreenPoint(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2) {
            activation = centre
        }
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
