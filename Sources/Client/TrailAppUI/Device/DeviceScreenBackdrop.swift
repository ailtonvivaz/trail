import CoreGraphics

/// What the Desktop paints on the device screen where no picture covers it.
///
/// Rule: the mirror never shows a black rectangle
/// without the device shell around it. Black inside a shell reads as a device whose screen is off;
/// black without one is a hole in the canvas. So dark is only ever painted inside a shell, and
/// without one the canvas stays the canvas, with any notice over it (`DeviceSurfaceOverlay`).
/// A device without shell artwork (an AVD without a skin) never gets a synthesized bezel either.
public enum DeviceScreenBackdrop: Equatable {
    /// Nothing is painted: the canvas shows through.
    case canvas
    /// A live screen before its first decoded frame, inside the shell: dark, as a device's screen
    /// is before it draws.
    case awaitingPicture
    /// A screen that is not running, inside the shell: a shade off black keeps the bezel's outline
    /// readable in dark mode.
    case notRunning

    public static func resolve(isLive: Bool, hasShell: Bool, hasPresentedFrame: Bool) -> Self {
        guard hasShell else { return .canvas }
        guard isLive else { return .notRunning }
        return hasPresentedFrame ? .canvas : .awaitingPicture
    }

    /// Where a screen-wide cover (the black a protected screen mirrors as, with its text) goes in
    /// the mirror's viewport. Inside a shell the viewport is the display opening; without one only
    /// the picture's own rectangle is screen, never the whole canvas. `nil` when there is no
    /// picture to cover yet: the cover then paints nothing.
    public static func screenRect(hasShell: Bool, viewport: CGRect, picture: CGRect?) -> CGRect? {
        hasShell ? viewport : picture
    }
}
