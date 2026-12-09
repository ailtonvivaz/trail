import SwiftUI
import TrailAppUI
import TrailMedia
import TrailMirror

/// What only this client puts in the shared canvas (`DeviceCanvasSlots`): who else controls the
/// device in the status pill, a finger (and an iPad's keyboard) as the screen's and the 3D mirror's
/// input, and the sample screen of the DEBUG scenarios. Everything else (shell, mirror, notices,
/// pills, cable notice) is the canvas's, as on Trail Desktop.
struct RemoteCanvasSlots: DeviceCanvasSlots {
    let workspace: RemoteDeviceWorkspace
    /// Where the device's picture is on screen (global) and its corner, which Full Screen grows
    /// out of and returns to.
    let onScreenFrame: @MainActor (CGRect, CGFloat) -> Void

    func screenInput(_ screen: CanvasScreenContext) -> some View {
        // Read here, on the main actor; the geometry reader only places them on screen.
        let picture = RemoteScreenLayout.pictureRect(screen, workspace: workspace)
        let cornerRadius = RemoteScreenLayout.cornerRadius(screen, picture: picture, workspace: workspace)
        // The fingers are drawn by the input itself, one touch each (the canvas's own touch draws
        // one).
        return RemoteScreenTouchInput(
            workspace: workspace,
            acceptsInput: workspace.controls.acceptsInput,
            devicePoint: { screen.devicePoint(at: $0) },
            place: { screen.transform?.viewPoint(fromNormalizedDevicePoint: $0) ?? .zero },
            reachArea: { [workspace] in workspace.mirrorArea }
        )
        .onGeometryChange(for: ScreenSource.self) { proxy in
            let viewport = proxy.frame(in: .global)
            return ScreenSource(
                frame: picture.offsetBy(dx: viewport.minX, dy: viewport.minY),
                cornerRadius: cornerRadius
            )
        } action: { source in
            onScreenFrame(source.frame, source.cornerRadius)
        }
    }

    @ViewBuilder
    func useActions(route: DeviceSurfaceRoute) -> some View {
        if let line = workspace.wifiConnection.line(device: RemoteWifiDevice(workspace.device), route: route) {
            WifiConnectionLine(
                line: line,
                controller: workspace.wifiConnection,
                isAndroid: workspace.device.platform == .android
            )
        }
    }

    func screenOverlay(_ screen: CanvasScreenContext) -> some View {
        SampleScreenOverlay(workspace: workspace, screen: screen)
    }

    func foldInput(_ fold: CanvasFoldContext) -> some View {
        RemoteFoldInput(
            workspace: workspace,
            driver: fold.driver,
            touch: fold.touch,
            acceptsInput: workspace.controls.acceptsInput
        )
    }

    private struct ScreenSource: Equatable {
        let frame: CGRect
        let cornerRadius: CGFloat
    }
}


/// Where the device's picture lands in the screen's viewport, for Full Screen and the sample
/// screen: the live picture where the stream's geometry fits it, else the whole display opening of
/// a shell, else the sample screen's shape fitted in the viewport.
@MainActor
enum RemoteScreenLayout {
    static func pictureRect(_ screen: CanvasScreenContext, workspace: RemoteDeviceWorkspace) -> CGRect {
        if let transform = screen.transform { return transform.fittedRect }
        let bounds = CGRect(origin: .zero, size: screen.viewport)
        guard !screen.hasShell else { return bounds }
        let logical = ScreenGeometry(device: workspace.device, pose: workspace.flatPose).logicalSize
        guard logical.width > 0, logical.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / logical.width, bounds.height / logical.height)
        let size = CGSize(width: logical.width * scale, height: logical.height * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// The display's corner at the picture's size: the shell's opening, the sample screen's own;
    /// a live picture without a shell is square.
    static func cornerRadius(_ screen: CanvasScreenContext, picture: CGRect, workspace: RemoteDeviceWorkspace) -> CGFloat {
        if screen.hasShell, let frame = workspace.deviceFrame.frame, frame.displayRect.width > 0 {
            return frame.cornerRadii.topLeft * screen.viewport.width / frame.displayRect.width
        }
        guard screen.transform == nil, workspace.isSample else { return 0 }
        let geometry = ScreenGeometry(device: workspace.device, pose: workspace.flatPose)
        guard geometry.logicalSize.width > 0 else { return 0 }
        return geometry.cornerRadius * picture.width / geometry.logicalSize.width
    }
}

/// The sample screen standing in for the video of a sample device that runs (DEBUG scenarios, no
/// Mac). Its interface turns inside the screen as the device is held, as the real one does.
private struct SampleScreenOverlay: View {
    let workspace: RemoteDeviceWorkspace
    let screen: CanvasScreenContext

    var body: some View {
        if workspace.isSample, workspace.device.isActive, screen.transform == nil {
            let geometry = ScreenGeometry(device: workspace.device, pose: workspace.flatPose)
            let rect = RemoteScreenLayout.pictureRect(screen, workspace: workspace)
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
                    cornerRadius: RemoteScreenLayout.cornerRadius(screen, picture: rect, workspace: workspace),
                    style: .continuous
                ))
                .overlay {
                    // As the live screen without a shell (`CanvasScreen`): a hairline sets it off.
                    if !screen.hasShell {
                        RoundedRectangle(
                            cornerRadius: RemoteScreenLayout.cornerRadius(screen, picture: rect, workspace: workspace),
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

