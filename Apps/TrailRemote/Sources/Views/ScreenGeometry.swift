import CoreGraphics
import TrailMedia
import TrailMirror

/// The device screen's native size in points (as its framebuffer is, never turned) and its
/// corner, for Full Screen and its eligibility. Turning the device turns the
/// whole view instead (`HeldDeviceView`), and the device's interface turns inside the screen.
/// A foldable mirrored on a flat client shows its lit screen flat: the cover screen closed, the
/// inner screen half open or open.
struct ScreenGeometry: Hashable {
    private(set) var logicalSize: CGSize
    let cornerRadius: CGFloat
    let showsHinge: Bool

    /// The interface's size when it is turned `turns` quarter turns inside the native screen.
    func contentSize(turns: Int) -> CGSize {
        turns.isMultiple(of: 2) ? logicalSize : CGSize(width: logicalSize.height, height: logicalSize.width)
    }

    /// The shape of the device's family, with the screen's aspect taken from the live stream when there is one
    init(device: RemoteDevice, pose: FoldPoseName, stream: MirrorStreamGeometry?) {
        self.init(device: device, pose: pose)
        guard let stream, stream.width > 0, stream.height > 0 else { return }
        let width = logicalSize.width
        logicalSize = CGSize(width: width, height: width * CGFloat(stream.height) / CGFloat(stream.width))
    }

    init(device: RemoteDevice, pose: FoldPoseName) {
        var size: CGSize
        var corner: CGFloat
        var hinge = false
        switch device.family {
        case .phone, .watch, .tv, .vision:
            size = CGSize(width: 402, height: 874)
            corner = 62
        case .tablet:
            size = CGSize(width: 1032, height: 1376)
            corner = 30
        case .foldable:
            switch pose {
            case .closed, .tent:
                // The cover screen; the tent stands it on its side.
                size = CGSize(width: 376, height: 832)
                corner = 48
                if pose == .tent { size = CGSize(width: size.height, height: size.width) }
            case .book, .open, .laptop:
                // The inner screen; the laptop holds it sideways, book and laptop half folded.
                size = CGSize(width: 752, height: 832)
                corner = 36
                hinge = pose != .open
                if pose == .laptop { size = CGSize(width: size.height, height: size.width) }
            }
        }
        if device.platform == .android { corner *= 0.6 }
        logicalSize = size
        cornerRadius = corner
        showsHinge = hinge
    }
}
