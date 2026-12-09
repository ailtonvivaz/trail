import SwiftUI
import TrailMedia
import TrailMirror

/// The device screen's native size in points (as its framebuffer is, never turned) and its
/// corner, for the sample screen, Full Screen and its eligibility. Turning the device turns the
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

    /// The mock's shape, with the screen's aspect taken from the live stream when there is one
    ///.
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

/// Sample content standing in for the decoded video frame. Product data, not UI copy: it stays
/// in English, like any app on the device would show it.
struct MockDeviceScreen: View {
    let device: RemoteDevice
    let geometry: ScreenGeometry

    var body: some View {
        VStack(spacing: 0) {
            statusBar
            appContent
            if device.platform == .android {
                Capsule()
                    .fill(.secondary)
                    .frame(width: 108, height: 4)
                    .padding(.vertical, 12)
            } else {
                Capsule()
                    .fill(.primary)
                    .frame(width: 140, height: 5)
                    .padding(.vertical, 8)
            }
        }
        .background(Color(.systemBackground))
        .environment(\.colorScheme, .light)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var statusBar: some View {
        HStack {
            Text(verbatim: "9:41").font(.system(size: 17, weight: .semibold))
            Spacer()
            Image(systemName: "cellularbars")
            Image(systemName: "wifi")
            Image(systemName: "battery.100")
        }
        .padding(.horizontal, 32)
        .padding(.top, device.platform == .ios ? 20 : 8)
        .frame(height: device.platform == .ios ? 54 : 32)
    }

    private var appContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(verbatim: "Trail Sample")
                .font(.system(size: 34, weight: .bold))
            HStack {
                Image(systemName: "magnifyingglass")
                Text(verbatim: "Search")
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(8)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 10))
            ForEach(Self.rows, id: \.title) { row in
                HStack(spacing: 16) {
                    Image(systemName: row.symbol)
                        .frame(width: 30, height: 30)
                        .foregroundStyle(.white)
                        .background(row.color, in: .rect(cornerRadius: 7))
                    Text(verbatim: row.title)
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                }
                .font(.system(size: 17))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }

    private struct Row {
        let title: String
        let symbol: String
        let color: Color
    }

    private static let rows: [Row] = [
        Row(title: "Messages", symbol: "message", color: .blue),
        Row(title: "Orders", symbol: "shippingbox", color: .green),
        Row(title: "Favorites", symbol: "star", color: .orange),
        Row(title: "Wallet", symbol: "creditcard", color: .purple),
        Row(title: "Settings", symbol: "gearshape", color: .gray),
    ]
}
