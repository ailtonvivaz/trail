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
    /// The same over and under it, for buttons on its top or bottom edge as held.
    public let verticalButtonRoom: CGFloat
    /// The shell's top and bottom edges on screen carry hardware buttons, as held.
    public let topButtons: Bool
    public let bottomButtons: Bool
    /// How far in from the shell's edge its body is, as a share of the shell's longer side
    /// (`MirrorDeviceFrame.bodyInsetShare`).
    public let bodyInsetShare: CGFloat

    public init(
        aspect: CGFloat,
        buttonRoom: CGFloat,
        verticalButtonRoom: CGFloat = 0,
        topButtons: Bool = false,
        bottomButtons: Bool = false,
        bodyInsetShare: CGFloat = 0
    ) {
        self.aspect = aspect
        self.buttonRoom = buttonRoom
        self.verticalButtonRoom = verticalButtonRoom
        self.topButtons = topButtons
        self.bottomButtons = bottomButtons
        self.bodyInsetShare = bodyInsetShare
    }

    /// `frame` held at `heldQuarterTurns` (nil: as it was drawn); nil until the shell has a size, and for
    /// a foldable, which the 3D scene draws.
    public init?(frame: MirrorDeviceFrame, heldQuarterTurns: Int?) {
        guard frame.frameSize.width > 0, frame.frameSize.height > 0, !frame.screenGeometry.isFoldable else { return nil }
        let shellTurns = frame.screenGeometry.contentRotation.rawValue
        let net = ((heldQuarterTurns ?? shellTurns) - shellTurns + 4) % 4
        let size = frame.frameSize
        let edges = frame.verticalButtonEdges(netQuarterTurns: net)
        self.init(
            aspect: net.isMultiple(of: 2) ? size.width / size.height : size.height / size.width,
            buttonRoom: frame.horizontalButtonRoom(netQuarterTurns: net),
            verticalButtonRoom: frame.horizontalButtonRoom(netQuarterTurns: net + 1),
            topButtons: edges.top,
            bottomButtons: edges.bottom,
            bodyInsetShare: frame.bodyInsetShare
        )
    }

    /// The height the 2D device's view takes in a view `width` wide: a window of its own opens sized
    /// from it, so it starts with the device filling it.
    public func fittedHeight(forWidth width: CGFloat) -> CGFloat {
        DeviceShellFit.height(forWidth: width, aspect: aspect, buttonRoom: buttonRoom) + verticalButtonRoom * 2
    }

    /// The view width whose fitted height is `height`.
    public func fittedWidth(forHeight height: CGFloat) -> CGFloat {
        max(0, height - verticalButtonRoom * 2) * aspect + buttonRoom * 2
    }

    /// What the view keeps between its edge and the shell's, beside and over the shell, in a view of
    /// `size`: the mirror caps the room at 6% of that side (`DeviceShellView`).
    public func inset(in size: CGSize) -> CGSize {
        CGSize(width: min(buttonRoom, size.width * 0.06), height: min(verticalButtonRoom, size.height * 0.06))
    }

    /// The slot (the view the device is laid out in) whose shell is `height` tall, the rooms beside
    /// and over it included (as wide as the shell needs, with no gap).
    public func slot(forShellHeight height: CGFloat) -> CGSize {
        CGSize(width: height * aspect + buttonRoom * 2, height: height + verticalButtonRoom * 2)
    }

    /// The tallest shell a slot of `size` holds; `covering`: the shortest whose slot covers `size`
    /// (a window that must reach a minimum on both sides).
    public func shellHeight(forSlot size: CGSize, covering: Bool) -> CGFloat {
        let byWidth = max(0, size.width - buttonRoom * 2) / max(aspect, 0.01)
        let byHeight = max(0, size.height - verticalButtonRoom * 2)
        return covering ? max(byWidth, byHeight) : min(byWidth, byHeight)
    }

    /// Where the shell is in a view of `size`: as large as fits past the room, centered.
    public func shellRect(in size: CGSize) -> CGRect {
        let inset = inset(in: size)
        let room = CGSize(width: max(0, size.width - inset.width * 2), height: max(0, size.height - inset.height * 2))
        let scale = min(room.width / max(aspect, 0.01), room.height)
        let fitted = CGSize(width: scale * aspect, height: scale)
        return CGRect(x: (size.width - fitted.width) / 2, y: (size.height - fitted.height) / 2,
                      width: fitted.width, height: fitted.height)
    }

    /// The body inside `shellRect`: the frame keeps room past it for the caps to slide out.
    public func bodyRect(in size: CGSize) -> CGRect {
        let shell = shellRect(in: size)
        let inset = bodyInsetShare * max(shell.width, shell.height)
        return shell.insetBy(dx: inset, dy: inset)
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
