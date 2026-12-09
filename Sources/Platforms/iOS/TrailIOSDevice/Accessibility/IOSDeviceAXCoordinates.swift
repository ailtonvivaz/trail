import Foundation
import TrailRuntime

/// Where a point lives. The accessibility tree draws the UI the way the app does, rotated with the device
/// (a landscape app reports a 874×402 root), while the HID digitizer is always the portrait panel.
/// This is the one conversion between the two, used by the element tap and the hit test.
public enum IOSDeviceAXCoordinates {
    /// A point normalized (0…1) in the UI's own space, as the snapshot's frames normalize, to the portrait
    /// panel space the HID digitizer wants. `held` is how the device is held: landscape-left rotates the UI
    /// counter-clockwise (`(1 − y, x)`), landscape-right clockwise (`(y, 1 − x)`). Upright, flat and unknown
    /// are the identity: an app that is portrait-only with the device on its side stays upright.
    public static func panelPoint(
        fromUI x: Double, _ y: Double, held: DevicePhysicalOrientation, uiIsLandscape: Bool
    ) -> (x: Double, y: Double) {
        guard uiIsLandscape else { return (x, y) }
        switch held {
        case .landscapeLeft: return (1 - y, x)
        case .landscapeRight: return (y, 1 - x)
        case .portrait, .portraitUpsideDown, .faceUp, .faceDown, .unknown: return (x, y)
        }
    }

    /// The same conversion for a point in points of the UI viewport.
    public static func panelPoint(
        inPoints point: ScreenPoint, viewport: ScreenRect, held: DevicePhysicalOrientation
    ) -> (x: Double, y: Double) {
        let width = max(viewport.width, 1)
        let height = max(viewport.height, 1)
        return panelPoint(
            fromUI: min(max((point.x - viewport.x) / width, 0), 1),
            min(max((point.y - viewport.y) / height, 0), 1),
            held: held, uiIsLandscape: viewport.width > viewport.height)
    }

    /// The inverse, for a hit test: a point of the panel (what a screenshot or the HID shows) to the UI space
    /// the accessibility service wants.
    public static func uiPoint(
        fromPanel x: Double, _ y: Double, held: DevicePhysicalOrientation, uiIsLandscape: Bool
    ) -> (x: Double, y: Double) {
        guard uiIsLandscape else { return (x, y) }
        switch held {
        case .landscapeLeft: return (y, 1 - x)
        case .landscapeRight: return (1 - y, x)
        case .portrait, .portraitUpsideDown, .faceUp, .faceDown, .unknown: return (x, y)
        }
    }
}
