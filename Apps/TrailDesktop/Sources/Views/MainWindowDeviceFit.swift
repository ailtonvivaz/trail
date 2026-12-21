import AppKit
import SwiftUI
import TrailAppUI

/// What the main window sizes itself from: the device and the shape its shell is drawn in now
/// (`DeviceWorkspaceController.drawnShape`). A change of it (another device, a turn, a foldable's
/// lit panel or posture) asks the window to fit the device once.
struct DrawnDeviceShape: Equatable {
    let deviceID: String
    /// Width over height of the shell as held.
    let aspect: CGFloat
    /// Room kept past each side of the shell for its hardware buttons.
    let buttonRoom: CGFloat
    /// The shell has hardware buttons on any edge: the canvas then keeps
    /// `DeviceCanvasLayout.buttonIconMargin` on each side, wherever they face.
    var hasButtons: Bool = false
}

/// The detail column's last size, read once by the window fit. A plain reference: writing it
/// invalidates nothing and nothing lays out from it (a measured width fed back into a frame hung
/// the window while the inspector was dragged).
final class DetailSizeProbe {
    var size = CGSize.zero
}

@MainActor
enum MainWindowDeviceFit {
    /// The canvas's height around the device besides its margins: the app pill, the controls row
    /// and the two gaps between them (`DeviceCanvasLayout.standard` spacing).
    static let canvasVerticalChrome: CGFloat = 32 + 38 + 16 + 16

    /// Beside the shell: the canvas's margin, or the wider one a shell with buttons keeps for their
    /// icons (`DeviceCanvas` keeps it whatever edge they face).
    static func sideMargin(for shape: DrawnDeviceShape) -> CGFloat {
        shape.hasButtons ? DeviceCanvasLayout.buttonIconMargin : DeviceCanvasView.margin
    }

    /// The detail width where the device is drawn at the scale its portrait gets, for a detail of this
    /// height; never under the detail minimum. In portrait the shell is as tall as the canvas lets it, so
    /// its long side is the available height. Turned sideways the long side is the width: the same
    /// length, not the height times the aspect (an iPhone at 2.2:1 would ask for twice the width and
    /// grow the window far past what the portrait showed). The canvas does not cap the device's size.
    static func idealDetailWidth(forHeight height: CGFloat, shape: DrawnDeviceShape) -> CGFloat {
        let deviceHeight = max(0, height - DeviceCanvasView.margin * 2 - canvasVerticalChrome)
        let deviceWidth = deviceHeight * min(shape.aspect, 1)
        return max(DeviceCanvasView.minimumWidth, deviceWidth + sideMargin(for: shape) * 2 + shape.buttonRoom * 2)
    }

    /// Grows the main window so the detail gets at least the ideal width for `shape`; never shrinks
    /// it (a window the person made wider stays). The leading edge stays and the window stays on
    /// its screen. Skipped in full screen, while the Gallery shows and before the detail has a size.
    static func fit(to shape: DrawnDeviceShape, detailSize: CGSize, showsGallery: Bool) {
        guard let window = MainWindowBridge.shared.window, !showsGallery,
              !window.styleMask.contains(.fullScreen), detailSize.width > 0 else { return }
        let ideal = idealDetailWidth(forHeight: detailSize.height, shape: shape)
        guard ideal > detailSize.width + 0.5 else { return }
        var frame = window.frame
        frame.size.width = max(window.minSize.width, frame.width - detailSize.width + ideal)
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            frame.size.width = min(frame.width, visible.width)
            frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
        }
        guard abs(frame.width - window.frame.width) > 0.5 else { return }
        window.animator().setFrame(frame, display: true)
    }
}
