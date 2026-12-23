import SwiftUI
import TrailMedia
import TrailMirror

/// Full Screen's device screen at `size`, in its native orientation: the video, the touch drawn under the finger and the finger and keyboard out to the device
/// (`RemoteScreenTouchInput`, the same input as the canvas's screen). The mirror itself is the
/// shared canvas (`DeviceCanvas`).
struct DeviceScreenView: View {
    let workspace: RemoteDeviceWorkspace
    let geometry: ScreenGeometry
    /// The screen's size on this display.
    let size: CGSize
    let cornerRadius: CGFloat
    let acceptsInput: Bool

    /// Esc on a hardware keyboard, instead of going to the device (Full Screen's way out).
    var onEscape: (() -> Void)?

    private var device: RemoteDevice { workspace.device }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        screen
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .overlay {
                RemoteScreenTouchInput(
                    workspace: workspace,
                    acceptsInput: acceptsInput,
                    devicePoint: { location in Self.isInside(location, size) ? normalized(location) : nil },
                    place: { CGPoint(x: $0.x * size.width, y: $0.y * size.height) },
                    onEscape: onEscape
                )
            }
            .contentShape(shape)
    }

    /// The video. The device's interface turns inside its native screen as the device is held,
    /// so it reads upright however the device is turned (as the real framebuffer does).
    @ViewBuilder
    private var screen: some View {
        if let stream = workspace.canvasStream {
            VideoDisplayView(bridge: stream.displayBridge)
                .frame(width: size.width, height: size.height)
                .background(Color.black)
                .overlay {
                    if case .ready = stream.state {} else { ProgressView().tint(.white) }
                }
        } else if device.isActive {
            placeholder
                .frame(width: size.width, height: size.height)
        } else {
            Color(uiColor: .secondarySystemBackground)
        }
    }

    /// A running device without a stream yet: as a stream that is starting.
    @ViewBuilder
    private var placeholder: some View {
        #if DEBUG
        if workspace.sample != nil {
            sampleScreen
        } else {
            startingScreen
        }
        #else
        startingScreen
        #endif
    }

    private var startingScreen: some View {
        Color.black.overlay { ProgressView().tint(.white) }
    }

    #if DEBUG
    private var sampleScreen: some View {
        let turns = workspace.heldTurns
        let content = geometry.contentSize(turns: turns)
        let scale = size.width / geometry.logicalSize.width
        return MockDeviceScreen(device: device, geometry: geometry)
            .frame(width: content.width, height: content.height)
            .rotationEffect(.degrees(Double(-turns) * 90))
            .frame(width: geometry.logicalSize.width, height: geometry.logicalSize.height)
            .scaleEffect(scale)
            .frame(width: size.width, height: size.height)
            .overlay {
                if geometry.showsHinge { hinge }
            }
    }

    private var hinge: some View {
        let wide = geometry.logicalSize.width > geometry.logicalSize.height
        return Rectangle()
            .fill(.black.opacity(0.08))
            .frame(width: wide ? nil : 2, height: wide ? 2 : nil)
            .allowsHitTesting(false)
    }
    #endif

    private static func isInside(_ location: CGPoint, _ size: CGSize) -> Bool {
        location.x >= 0 && location.y >= 0 && location.x <= size.width && location.y <= size.height
    }

    private func normalized(_ location: CGPoint) -> CGPoint {
        CGPoint(
            x: min(max(location.x / size.width, 0), 1),
            y: min(max(location.y / size.height, 0), 1)
        )
    }
}
