import SwiftUI
import TrailMirror

/// The 2D shell as the canvas draws it now: its width over height after the device's hold, and the
/// room its hardware buttons take beside it. The one source a window sizes itself from, and the
/// canvas fits the device's height from.
public struct DeviceDrawnShell: Equatable, Sendable {
    /// Width over height of the shell as held.
    public let aspect: CGFloat
    /// Room kept past each side of the shell for its hardware buttons.
    public let buttonRoom: CGFloat

    public init(aspect: CGFloat, buttonRoom: CGFloat) {
        self.aspect = aspect
        self.buttonRoom = buttonRoom
    }

    /// `frame` held at `heldQuarterTurns` (nil: as it was drawn); nil until the shell has a size.
    public init?(frame: MirrorDeviceFrame, heldQuarterTurns: Int?) {
        guard frame.frameSize.width > 0, frame.frameSize.height > 0 else { return nil }
        let shellTurns = frame.screenGeometry.isFoldable ? 0 : frame.screenGeometry.contentRotation.rawValue
        let net = ((heldQuarterTurns ?? shellTurns) - shellTurns + 4) % 4
        let size = frame.frameSize
        self.init(
            aspect: net.isMultiple(of: 2) ? size.width / size.height : size.height / size.width,
            buttonRoom: frame.horizontalButtonRoom(netQuarterTurns: net)
        )
    }

    /// What the view keeps between its edge and the shell's, beside the shell, in a view `size`
    /// wide: the mirror caps the room at 6% of the width (`DeviceShellView`).
    public func inset(in size: CGSize) -> CGSize {
        CGSize(width: min(buttonRoom, size.width * 0.06), height: 0)
    }
}

extension DeviceCanvasModel {
    /// The shell as drawn now; nil until it resolves.
    public var drawnShell: DeviceDrawnShell? {
        deviceFrame.frame.flatMap { DeviceDrawnShell(frame: $0, heldQuarterTurns: heldQuarterTurns) }
    }
}
