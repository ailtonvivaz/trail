#if DEBUG
import SwiftUI
import TrailAppUI
import TrailMirror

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
            Image(symbol: "trail.wifi")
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
                    Image(symbol: row.symbol)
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
        Row(title: "Settings", symbol: "trail.settings", color: .gray),
    ]
}

/// The sample screen standing in for the video of a sample device that runs (DEBUG scenarios, no
/// Mac). Its interface turns inside the screen as the device is held, as the real one does.
struct SampleScreenOverlay: View {
    let workspace: MobileDeviceWorkspace
    let screen: CanvasScreenContext

    var body: some View {
        if workspace.sample != nil, workspace.device.isActive, screen.transform == nil {
            let geometry = ScreenGeometry(device: workspace.device, pose: workspace.flatPose)
            let rect = MobileScreenLayout.pictureRect(screen, workspace: workspace)
            // Only a device drawn turned (in its shell, or a physical Android device) turns the
            // interface back inside it.
            let turns = screen.hasShell || workspace.physicalAndroidHeldTurns != nil
                ? (workspace.heldQuarterTurns ?? 0) : 0
            let content = geometry.contentSize(turns: turns)
            let scale = geometry.logicalSize.width > 0 ? rect.width / geometry.logicalSize.width : 1
            MockDeviceScreen(device: workspace.device, geometry: geometry)
                .frame(width: content.width, height: content.height)
                .rotationEffect(.degrees(Double(-turns) * 90))
                .frame(width: geometry.logicalSize.width, height: geometry.logicalSize.height)
                .scaleEffect(scale)
                .frame(width: rect.width, height: rect.height)
                .overlay {
                    if geometry.showsHinge { hinge(geometry) }
                }
                .clipShape(RoundedRectangle(
                    cornerRadius: MobileScreenLayout.cornerRadius(screen, picture: rect, workspace: workspace),
                    style: .continuous
                ))
                .overlay {
                    // As the live screen without a shell (`CanvasScreen`): a hairline sets it off.
                    if !screen.hasShell {
                        RoundedRectangle(
                            cornerRadius: MobileScreenLayout.cornerRadius(screen, picture: rect, workspace: workspace),
                            style: .continuous
                        )
                        .strokeBorder(.separator, lineWidth: 1)
                    }
                }
                .position(x: rect.midX, y: rect.midY)
                .allowsHitTesting(false)
        }
    }

    private func hinge(_ geometry: ScreenGeometry) -> some View {
        let wide = geometry.logicalSize.width > geometry.logicalSize.height
        return Rectangle()
            .fill(.black.opacity(0.08))
            .frame(width: wide ? nil : 2, height: wide ? 2 : nil)
    }
}
#endif
