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

    /// `frame` held at `heldQuarterTurns` (nil: as it was drawn); nil until the shell has a size, and for
    /// a foldable, which the 3D scene draws.
    public init?(frame: MirrorDeviceFrame, heldQuarterTurns: Int?) {
        guard frame.frameSize.width > 0, frame.frameSize.height > 0, !frame.screenGeometry.isFoldable else { return nil }
        let shellTurns = frame.screenGeometry.contentRotation.rawValue
        let net = ((heldQuarterTurns ?? shellTurns) - shellTurns + 4) % 4
        let size = frame.frameSize
        self.init(
            aspect: net.isMultiple(of: 2) ? size.width / size.height : size.height / size.width,
            buttonRoom: frame.horizontalButtonRoom(netQuarterTurns: net)
        )
    }

    /// The height the 2D device's view takes in a view `width` wide: a window of its own opens sized
    /// from it, so it starts with the device filling it.
    public func fittedHeight(forWidth width: CGFloat) -> CGFloat {
        DeviceShellFit.height(forWidth: width, aspect: aspect, buttonRoom: buttonRoom)
    }

    /// The view width whose fitted height is `height`.
    public func fittedWidth(forHeight height: CGFloat) -> CGFloat {
        height * aspect + buttonRoom * 2
    }

    /// What the view keeps between its edge and the shell's, beside the shell, in a view `size`
    /// wide: the mirror caps the room at 6% of the width (`DeviceShellView`).
    public func inset(in size: CGSize) -> CGSize {
        CGSize(width: min(buttonRoom, size.width * 0.06), height: 0)
    }

    /// Where the shell is in a view of `size`: as large as fits past the room, centered.
    public func shellRect(in size: CGSize) -> CGRect {
        let inset = inset(in: size)
        let room = CGSize(width: max(0, size.width - inset.width * 2), height: size.height)
        let scale = min(room.width / max(aspect, 0.01), room.height)
        let fitted = CGSize(width: scale * aspect, height: scale)
        return CGRect(x: (size.width - fitted.width) / 2, y: (size.height - fitted.height) / 2,
                      width: fitted.width, height: fitted.height)
    }
}

extension DeviceCanvasModel {
    /// The shell as drawn now; nil until it resolves.
    public var drawnShell: DeviceDrawnShell? {
        deviceFrame.frame.flatMap { DeviceDrawnShell(frame: $0, heldQuarterTurns: heldQuarterTurns) }
    }
}

/// The height the 2D device's view takes in a view `width` wide: the mirror keeps `buttonRoom` (at most
/// 6% of that width) free on each side, so the shell's width is what is left and its height follows
/// from its aspect.
enum DeviceShellFit {
    static func height(forWidth width: CGFloat, aspect: CGFloat, buttonRoom: CGFloat) -> CGFloat {
        let room = min(buttonRoom, width * 0.06)
        return max(0, (width - room * 2) / max(aspect, 0.01))
    }
}
