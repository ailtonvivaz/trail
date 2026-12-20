import SwiftUI
import TrailAppUI
import TrailClient
import TrailMedia
import TrailMirror

/// What only the Desktop puts in the shared canvas (`DeviceCanvasSlots`): the app pill, the status
/// pill's content, its notices under the device's ladder (an install among them), the Simulator
/// services switch on the device-off notice, the Wi-Fi line above Use, the capture pill, the
/// inspectors' marks and the protected screen over the screen, and the pointer and keyboard as
/// the screen's input. The paired client has none of these operations yet.
struct DesktopCanvasSlots: DeviceCanvasSlots {
    let workspace: DeviceWorkspaceController
    /// The device's own window: no app pill (choosing and driving the app stays in the main one).
    var detached = false
    /// An app file is dragged over the canvas (`DeviceCanvasView`).
    var isInstallDropTargeted = false
    /// Whether a video recording is active on this device (Capture never drops while recording).
    var isRecording = false
    /// How the device's own window is dressed; nil in the main window.
    var detachedChrome: DetachedChromeModel?

    var hasTrailingCapture: Bool { true }

    func shellDecoration(_ shell: CanvasShellContext) -> DetachedShellDecoration {
        DetachedShellDecoration(chrome: detached ? detachedChrome : nil, shell: shell)
    }

    @ViewBuilder
    func header() -> some View {
        if !detached {
            ApplicationPill(
                controller: workspace.applications,
                platform: workspace.device.platform,
                presence: workspace.presence,
                touches: workspace.stream.remoteTouches,
                actionsEnabled: workspace.acceptsApplicationActions && !workspace.canvasMirrorIsDown
            )
        }
    }

    func status() -> some View {
        DeviceStatusPill(workspace: workspace)
    }

    func notice(coveredByDevice: Bool) -> some View {
        ZStack {
            DesktopSurfaceNotice(workspace: workspace, coveredByDevice: coveredByDevice)
            // An install reports over a live screen whatever the ladder says, except while watching another Trail.
            if workspace.showsLiveScreen, workspace.watchStream == nil {
                ApplicationInstallFeedback(workspace: workspace, isTargeted: isInstallDropTargeted)
            }
        }
    }

    /// A failure's Details and Copy, as the Desktop's own notices show them.
    @ViewBuilder
    func surfaceAccessory(_ surface: DeviceSurface) -> some View {
        if let error = workspace.surfaceError(for: surface) {
            NoticeErrorDetails(error: error)
        }
    }

    @ViewBuilder
    func offActions() -> some View {
        if workspace.device.platform == .iOS {
            SystemServicesPowerSwitch(controller: workspace.services, deviceID: workspace.device.id)
        }
    }

    @ViewBuilder
    func useActions(route: DeviceSurfaceRoute) -> some View {
        if let line = workspace.wifiConnection.line(
            device: workspace.device,
            route: route
        ) {
            WifiConnectionLine(
                line: line,
                controller: workspace.wifiConnection,
                isAndroid: workspace.device.platform == .android
            )
        }
    }

    func trailingPills(glass: Namespace.ID) -> some View {
        DeviceCaptureControls(workspace: workspace, glass: glass)
    }

    func screenOverlay(_ screen: CanvasScreenContext) -> some View {
        DesktopScreenOverlay(workspace: workspace, screen: screen)
    }

    func screenInput(_ screen: CanvasScreenContext) -> some View {
        Color.clear
            .mirrorInputSurface(
                workspace: workspace,
                touch: screen.touch,
                touchPointerShape: screen.transform.map(TouchPointerPicture.flatShape(in:)),
                viewPoint: screen.transform.map { transform in
                    { (point: CGPoint) -> CGPoint? in transform.viewPoint(fromNormalizedDevicePoint: point) }
                },
                screenAspect: screen.transform.map { transform in
                    { () -> Double? in Double(transform.sourceSize.width / transform.sourceSize.height) }
                }
            ) { location in
                screen.devicePoint(at: location)
            }
    }

    func foldInput(_ fold: CanvasFoldContext) -> some View {
        DesktopFoldInput(workspace: workspace, fold: fold)
    }
}

/// Over the live 2D screen: the Elements and perception inspectors' marks, and what a screen
/// hidden from captures shows.
private struct DesktopScreenOverlay: View {
    @Bindable var workspace: DeviceWorkspaceController
    let screen: CanvasScreenContext

    var body: some View {
        ZStack {
            if let transform = screen.transform {
                perceptionOverlays(transform: transform)
                accessibilityOverlays(transform: transform)
            }
            // A screen hidden from captures mirrors black: what is there is written on it,
            // inside the display opening (only the picture's rectangle without a shell), so it
            // turns with the device. Its black fill and text pass touch through to the input
            // surface, which sends keyboard input to the device. Only its own controls take input.
            // Without a picture yet and no shell, the mirror-down notice speaks instead.
            if let rect = DeviceScreenBackdrop.screenRect(
                hasShell: screen.hasShell,
                viewport: CGRect(origin: .zero, size: screen.viewport),
                picture: screen.transform?.fittedRect
            ) {
                ProtectedScreenContent(workspace: workspace, paintsScreen: screen.hasShell)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
    }

    /// The element marker Elementos draws over the mirror.
    private func marker(_ rect: CGRect, selected: Bool) -> some View {
        Rectangle()
            .fill(Color.accentColor.opacity(selected ? 0.12 : 0.06))
            .overlay {
                Rectangle()
                    .stroke(Color.accentColor.opacity(selected ? 1 : 0.7), lineWidth: selected ? 2 : 1)
            }
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func accessibilityOverlays(transform: ScreenCoordinateTransform) -> some View {
        if let observation = workspace.accessibility.elements.observation {
            if let hovered = workspace.accessibility.elements.hoveredNode,
               hovered.index != workspace.accessibility.elements.selectedNodeIndex {
                accessibilityOverlay(
                    node: hovered,
                    observation: observation,
                    transform: transform,
                    selected: false
                )
            }
            if let selected = workspace.accessibility.elements.selectedNode {
                accessibilityOverlay(
                    node: selected,
                    observation: observation,
                    transform: transform,
                    selected: true
                )
            }
        }
    }

    @ViewBuilder
    private func accessibilityOverlay(
        node: DesktopAccessibilityNode,
        observation: DesktopAccessibilityObservation,
        transform: ScreenCoordinateTransform,
        selected: Bool
    ) -> some View {
        if let frame = node.frame,
           let normalized = transform.normalizedDeviceRect(
               fromScreenPointRect: frame,
               screenGeometry: observation.geometry
           ) {
            marker(transform.viewRect(fromNormalizedDeviceRect: normalized), selected: selected)
        }
    }

    @ViewBuilder
    private func perceptionOverlays(transform: ScreenCoordinateTransform) -> some View {
        if workspace.perception.overlaysVisible,
           let snapshot = workspace.perception.snapshot {
            ForEach(snapshot.elements) { element in
                if let normalized = transform.normalizedDeviceRect(
                    fromScreenPointRect: element.frame,
                    screenGeometry: snapshot.geometry
                ) {
                    let rect = transform.viewRect(fromNormalizedDeviceRect: normalized)
                    let selected = element.id == workspace.perception.selectedElementID
                    let hovered = element.id == workspace.perception.hoveredElementID
                        && !selected
                    let color = selected ? Color.accentColor : Color.yellow
                    Rectangle()
                        .fill(color.opacity(selected ? 0.12 : hovered ? 0.08 : 0))
                        .overlay {
                            Rectangle()
                                .stroke(
                                    color.opacity(selected ? 1 : hovered ? 0.9 : 0.55),
                                    lineWidth: selected ? 2 : hovered ? 1.5 : 1
                                )
                        }
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

/// The 3D mirror's input on the Desktop: the same input surface as the 2D mirror, a drag off the
/// lit screen turning the model, the trackpad's rotate rolling it, and the Elements tool's hover
/// and selection marked on the lit screen.
private struct DesktopFoldInput: View {
    @Bindable var workspace: DeviceWorkspaceController
    let fold: CanvasFoldContext
    @State private var rolling = false
    /// The device's own window: a drag off the lit screen moves it (the 3D model has no bezel to grab).
    @Environment(\.detachedChrome) private var chrome
    @State private var windowDrag = DetachedWindowDrag()

    private var driver: FoldDeviceDriver { fold.driver }

    private var backgroundDrag: MirrorBackgroundDrag {
        guard chrome != nil else {
            return MirrorBackgroundDrag(
                began: { driver.beginTurn(.pan) },
                changed: { driver.turned(pan: $0) },
                ended: { driver.endTurn(.pan) }
            )
        }
        return MirrorBackgroundDrag(
            began: { windowDrag.begin() },
            changed: { _ in windowDrag.move() },
            ended: { windowDrag.end() }
        )
    }

    var body: some View {
        Color.clear
            .mirrorInputSurface(
                workspace: workspace,
                touch: fold.touch,
                backgroundDrag: backgroundDrag,
                touchPointerShape: { driver.mirror.touchRingViewShape(at: $0) },
                viewPoint: { driver.mirror.viewPoint(forNormalizedDevicePoint: $0) },
                screenAspect: { driver.mirror.screenAspectRatio }
            ) { location in
                driver.mirror.normalizedDevicePoint(atViewPoint: location)
            }
            // The trackpad's rotate turns the model about the view axis.
            .simultaneousGesture(rollGesture)
            .onChange(of: accessibilityHighlights, initial: true) { _, highlights in
                driver.mirror.highlightsChanged(highlights)
            }
    }

    private var rollGesture: some Gesture {
        RotateGesture()
            .onChanged { value in
                if !rolling {
                    guard driver.beginTurn(.roll) else { return }
                    rolling = true
                }
                // SwiftUI's rotation runs clockwise on screen; the turn counts counterclockwise.
                driver.turned(roll: -value.rotation.degrees)
            }
            .onEnded { _ in
                guard rolling else { return }
                rolling = false
                driver.endTurn(.roll)
            }
    }

    /// The Elements tool's hover and selection, as the 2D mirror marks them.
    private var accessibilityHighlights: [FoldScreenHighlight] {
        let elements = workspace.accessibility.elements
        guard let observation = elements.observation else { return [] }
        var highlights: [FoldScreenHighlight] = []
        if let hovered = elements.hoveredNode,
           hovered.index != elements.selectedNodeIndex,
           let mark = FoldScreenHighlight(node: hovered, geometry: observation.geometry, selected: false) {
            highlights.append(mark)
        }
        if let selected = elements.selectedNode,
           let mark = FoldScreenHighlight(node: selected, geometry: observation.geometry, selected: true) {
            highlights.append(mark)
        }
        return highlights
    }
}

/// Moves the key window by the pointer's own travel: a drag inside the window it moves reports its
/// translation in a space that moves with it, so the screen's pointer position is what counts.
@MainActor
final class DetachedWindowDrag {
    private var start: (mouse: NSPoint, origin: NSPoint)?

    func begin() -> Bool {
        guard let window = NSApp.keyWindow else { return false }
        start = (NSEvent.mouseLocation, window.frame.origin)
        return true
    }

    func move() {
        guard let start, let window = NSApp.keyWindow else { return }
        let mouse = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(
            x: start.origin.x + mouse.x - start.mouse.x,
            y: start.origin.y + mouse.y - start.mouse.y
        ))
    }

    func end() { start = nil }
}
