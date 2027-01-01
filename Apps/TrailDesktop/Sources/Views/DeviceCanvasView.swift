import SwiftUI
import TrailAppUI
import TrailMedia
import TrailMirror

/// The Desktop around the shared canvas (`DeviceCanvas`): an app file dropped anywhere installs,
/// the last screenshot slides in at the corner, Android's protected screens are followed, and a
/// foldable rests in 3D while off. Everything else is the canvas's, with the Desktop's own parts
/// in `DesktopCanvasSlots`.
struct DeviceCanvasView: View {
    @Bindable var workspace: DeviceWorkspaceController
    /// In the device's own window (`DetachedDeviceWindows`): no app pill (choosing and driving the
    /// app stays in the main window), no top margin (the title bar separates), pills closer, and
    /// who else uses the device as its own pill in the controls.
    var detached = false
    /// Takes the app files dropped on a device that installs none (it only runs one app).
    var openFiles: (([URL]) -> Bool)?
    /// Off while the canvas moves over what is behind it.
    var paintsBackground = true
    /// The pills are away while the canvas goes back to where it grew from.
    var hidesPills = false
    @Environment(CaptureLibrary.self) private var captures
    @State private var isInstallDropTargeted = false
    /// How the device's own window is dressed; nil in the main window.
    @Environment(\.detachedChrome) private var chrome

    /// Space around the app pill, the mirror and the device controls.
    static let margin: CGFloat = DeviceCanvasLayout.margin
    /// The widest control row any device has: an Android foldable's system pill (Home, Back,
    /// Rotate), body pill and capture pill (Screenshot, Record, Captures), 8pt apart.
    static let widestControls: CGFloat = 400
    /// The detached window's spacing (Device Hub): pills 10pt under the shell, 12pt above the edge.
    static let detachedControlsSpacing: CGFloat = DeviceCanvasLayout.compactControlsSpacing
    static let detachedBottomMargin: CGFloat = DeviceCanvasLayout.compactBottomMargin
    /// Narrowest canvas: the widest control row plus the margins, so the controls never stack.
    static let minimumWidth: CGFloat = margin * 2 + widestControls

    private var isLive: Bool { workspace.showsLiveScreen }
    private var watchesProtectedScreen: Bool {
        workspace.device.runsSystem && workspace.device.platform == .android && workspace.isReady && !workspace.canvasMirrorIsDown
    }

    private var layout: DeviceCanvasLayout {
        guard detached else { return .standard }
        var layout = DeviceCanvasLayout.compact
        // The device's own window hides its controls with the rest of its chrome, and over a
        // see-through window the pills use regular glass.
        layout.window = DeviceCanvasWindow(
            controlsHidden: chrome.map { !$0.shown } ?? false,
            regularGlass: chrome?.usesCapsule ?? false,
            hasBar: chrome?.usesCapsule ?? false,
            // A see-through window keeps the room for a foldable open, so a fold never resizes it.
            foldReservedAspect: chrome?.transparent == true ? chrome?.foldReservedAspect : nil,
            turnSlot: chrome?.turnLayout?.slot,
            turnUpright: chrome?.turnLayout?.upright
        )
        return layout
    }

    var body: some View {
        DeviceCanvas(
            model: workspace,
            slots: DesktopCanvasSlots(
                workspace: workspace,
                detached: detached,
                isInstallDropTargeted: isInstallDropTargeted,
                isRecording: captures.isRecording(deviceID: workspace.device.id),
                // With no home screen behind the app, a touch on its last picture would act blind.
                allowsScreenInput: workspace.device.showsHomeScreen || !workspace.instanceInBackground,
                detachedChrome: chrome
            ),
            layout: layout,
            // The main window shows who else uses the device in its app pill.
            showsPresencePill: detached,
            hidesPills: hidesPills
        )
        // An app file dropped anywhere on the canvas installs on this device, over the 2D and
        // the 3D mirror alike; the screen shows where it goes.
        .contentShape(.rect)
        .dropDestination(for: URL.self) { candidates, _ in
            if let scenario = candidates.first(where: ScenarioWindows.isScenario) {
                workspace.openScenarioFile(scenario)
                return true
            }
            // Installing under a Scenario, an agent, or while watching another Trail would act on
            // a device this workspace does not drive.
            guard workspace.device.installsApplications else { return openFiles?(candidates) ?? false }
            guard isLive, workspace.watchStream == nil, !workspace.presence.isLocked else { return false }
            return workspace.applications.install(
                candidates: candidates,
                platform: workspace.device.platform
            )
        } isTargeted: { isTargeted in
            isInstallDropTargeted = isTargeted && isLive && workspace.watchStream == nil && (Self.draggedScenario || (workspace.device.installsApplications && !workspace.presence.isLocked))
        }
        // Android hides FLAG_SECURE screens from the stream: while the mirror is live, the
        // workspace follows whether one is in front (`ProtectedScreenContent`).
        .task(id: ProtectedScreenWatch(
            workspaceID: ObjectIdentifier(workspace),
            active: watchesProtectedScreen
        )) {
            guard watchesProtectedScreen else { return }
            await workspace.protectedScreen.watch()
        }
        // A device with a 3D model rests in 3D while not live (`syncFoldRest`).
        .task(id: FoldRestKey(
            live: isLive,
            resting: DeviceWorkspaceController.restsInBootPosture(workspace.state),
            restShell: workspace.deviceFrame.restShell,
            // A stop lets the mirror go (`quiesceLocalOwners`): the rest takes it again.
            mirrorActive: workspace.foldMirror.isActive,
            model: workspace.device.foldModel
        )) {
            workspace.syncFoldRest()
        }
        // A see-through window shows what is behind it, or its own background (`DetachedChromeAutoHide`).
        .background(chrome?.transparent == true || !paintsBackground ? Color.clear : Color(nsColor: .underPageBackgroundColor))
        .background { MirrorWindowVisibility(stream: workspace.canvasStream ?? workspace.stream) }
        .animation(.snappy(duration: 0.2), value: workspace.screenshotExportState)
        .animation(.snappy(duration: 0.2), value: workspace.state)
    }

    /// Whether the drag over the canvas carries a Scenario file: it opens, it is not installed.
    static var draggedScenario: Bool {
        let urls = NSPasteboard(name: .drag).readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
        return urls.contains(where: ScenarioWindows.isScenario)
    }

    private struct FoldRestKey: Hashable {
        let live: Bool
        let resting: Bool
        let restShell: DeviceFrameController.RestShell
        let mirrorActive: Bool
        let model: FoldDeviceModel?
    }

    private struct ProtectedScreenWatch: Hashable {
        let workspaceID: ObjectIdentifier
        let active: Bool
    }
}

/// An app install over the device area: the dashed drop zone and a notice while a file is
/// dragged over it, then the install's progress and result in the same notice.
struct ApplicationInstallFeedback: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var workspace: DeviceWorkspaceController
    let isTargeted: Bool

    private var applications: ApplicationController { workspace.applications }

    private enum Phase: Equatable {
        case dragging
        case installing
        case succeeded(generation: UInt64)
        case failed(PresentationError)

        var isFailure: Bool {
            if case .failed = self { true } else { false }
        }
    }

    private var phase: Phase? {
        if isTargeted { return .dragging }
        if applications.activeOperation?.operation == .install { return .installing }
        switch applications.lifecycleFeedback {
        case let .succeeded(generation, .install): return .succeeded(generation: generation)
        case let .failed(_, .install, error): return .failed(error)
        default: return nil
        }
    }

    var body: some View {
        ZStack {
            if isTargeted {
                CanvasDropZone()
                    .padding(8)
                    .transition(.opacity)
            }
            if let phase {
                CanvasNotice { content(phase) }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.snappy(duration: 0.2), value: phase)
    }

    @ViewBuilder
    private func content(_ phase: Phase) -> some View {
        VStack(spacing: 8) {
            switch phase {
            case .dragging where DeviceCanvasView.draggedScenario:
                Image(symbol: "trail.scenario")
                    .transition(reduceMotion ? .identity : AnyTransition(.symbolEffect(.drawOn.individually)))
                    .font(.title)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("scenario.drop_target")
                    .font(.headline)
                Text("scenario.drop_hint")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .dragging:
                Image(systemName: "square.and.arrow.down")
                    .font(.title)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("application.install.drop_target")
                    .font(.headline)
                Text("application.install.drop_hint \(extensions) \(workspace.device.name)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case .installing:
                ProgressView()
                Text("app_pill.busy.install")
                    .font(.headline)
            case let .succeeded(generation):
                Image(symbol: "trail.success-fill")
                    .font(.title)
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Group {
                    if let name = applications.installedArtifactName {
                        Text("applications.install.succeeded \(name)")
                    } else {
                        Text("applications.install.succeeded_generic")
                    }
                }
                .font(.headline)
                .task(id: generation) {
                    do {
                        // Long enough to reach Open.
                        try await Task.sleep(for: .seconds(6))
                    } catch {
                        DesktopLog.application.debug("Install confirmation dismissal cancelled")
                        return
                    }
                    if applications.lifecycleFeedback?.generation == generation {
                        applications.dismissLifecycleFeedback()
                    }
                }
                // Installing never opens the app; the result offers it when the daemon named it.
                if applications.installedApplicationID != nil {
                    Button("app_pill.open") {
                        applications.dismissLifecycleFeedback()
                        applications.openInstalledApplication()
                    }
                    .buttonStyle(.glassProminent)
                    .padding(.top, 4)
                }
            case let .failed(error):
                Image(symbol: "trail.warning-fill")
                    .font(.title)
                    .symbolRenderingMode(.multicolor)
                    .accessibilityHidden(true)
                Text("application.install.failed")
                    .font(.headline)
                Text(error.localizationKey)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                ErrorDetailsBlock(text: error.detailsText, disclosure: ErrorDetailsDisclosure(), animatesInPlace: true)
                    .id(error.id)
                    .padding(.top, 4)
                Button("action.close", action: applications.dismissLifecycleFeedback)
                    .padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        // One element while it only reports; a failure keeps Details and Copy reachable.
        .accessibilityElement(children: phase.isFailure ? .contain : .combine)
    }

    private var extensions: String {
        ApplicationArtifactPolicy.displayExtensions(for: workspace.device.platform)
    }
}
