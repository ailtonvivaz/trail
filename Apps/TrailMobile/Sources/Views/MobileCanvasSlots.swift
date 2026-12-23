import SwiftUI
import TrailAppUI
import TrailMedia
import TrailMirror

/// What only this client puts in the shared canvas (`DeviceCanvasSlots`): who else controls the
/// device in the status pill and a finger (and an iPad's keyboard) as the screen's and the 3D mirror's
/// input (DEBUG scenarios add the sample screen). Everything else (shell, mirror, notices,
/// pills, cable notice) is the canvas's, as on Trail Desktop.
struct MobileCanvasSlots: DeviceCanvasSlots {
    let workspace: MobileDeviceWorkspace
    /// Where the device's picture is on screen (global) and its corner, which Full Screen grows
    /// out of and returns to.
    let onScreenFrame: @MainActor (CGRect, CGFloat) -> Void

    func screenInput(_ screen: CanvasScreenContext) -> some View {
        // Read here, on the main actor; the geometry reader only places them on screen.
        let picture = MobileScreenLayout.pictureRect(screen, workspace: workspace)
        let cornerRadius = MobileScreenLayout.cornerRadius(screen, picture: picture, workspace: workspace)
        // The fingers are drawn by the input itself, one touch each (the canvas's own touch draws
        // one).
        return MobileScreenTouchInput(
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

    @ViewBuilder
    func screenOverlay(_ screen: CanvasScreenContext) -> some View {
        #if DEBUG
        SampleScreenOverlay(workspace: workspace, screen: screen)
        #endif
    }

    func foldInput(_ fold: CanvasFoldContext) -> some View {
        MobileFoldInput(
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


/// Where the device's picture lands in the screen's viewport, for Full Screen: the live picture
/// where the stream's geometry fits it, else the whole display opening of a shell, else the shape
/// of the device's family fitted in the viewport.
@MainActor
enum MobileScreenLayout {
    static func pictureRect(_ screen: CanvasScreenContext, workspace: MobileDeviceWorkspace) -> CGRect {
        if let transform = screen.transform { return transform.fittedRect }
        let bounds = CGRect(origin: .zero, size: screen.viewport)
        guard !screen.hasShell else { return bounds }
        let logical = ScreenGeometry(device: workspace.device, pose: workspace.flatPose).logicalSize
        guard logical.width > 0, logical.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let scale = min(bounds.width / logical.width, bounds.height / logical.height)
        let size = CGSize(width: logical.width * scale, height: logical.height * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    /// The display's corner at the picture's size: the shell's opening; a picture without a shell
    /// is square.
    static func cornerRadius(_ screen: CanvasScreenContext, picture: CGRect, workspace: MobileDeviceWorkspace) -> CGFloat {
        if screen.hasShell, let frame = workspace.deviceFrame.frame, frame.displayRect.width > 0 {
            return frame.cornerRadii.topLeft * screen.viewport.width / frame.displayRect.width
        }
        #if DEBUG
        if screen.transform == nil, workspace.sample != nil {
            let geometry = ScreenGeometry(device: workspace.device, pose: workspace.flatPose)
            guard geometry.logicalSize.width > 0 else { return 0 }
            return geometry.cornerRadius * picture.width / geometry.logicalSize.width
        }
        #endif
        return 0
    }
}
