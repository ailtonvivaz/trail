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

    /// The height the 2D device's view takes in a view `width` wide (`DeviceShellFit`): a window of its
    /// own is sized from it, so it opens with no room left over under the controls.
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
}

extension DeviceCanvasModel {
    /// The shell as drawn now; nil until it resolves.
    public var drawnShell: DeviceDrawnShell? {
        deviceFrame.frame.flatMap { DeviceDrawnShell(frame: $0, heldQuarterTurns: heldQuarterTurns) }
    }
}

/// Fits the 2D device's view to the height the shell needs, so what a window of its own has left
/// over goes under the controls and never as a gap around the device. The view is as wide as it is
/// offered; the mirror keeps `buttonRoom` (at most 6% of that width) free on each side, so the
/// shell's width is what is left and its height follows from its aspect.
struct DeviceShellFit: Layout {
    let aspect: CGFloat
    let buttonRoom: CGFloat

    static func height(forWidth width: CGFloat, aspect: CGFloat, buttonRoom: CGFloat) -> CGFloat {
        let room = min(buttonRoom, width * 0.06)
        return max(0, (width - room * 2) / max(aspect, 0.01))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 300
        let height = Self.height(forWidth: width, aspect: aspect, buttonRoom: buttonRoom)
        return CGSize(width: width, height: min(height, proposal.height ?? .infinity))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }
}
