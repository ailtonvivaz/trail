import SwiftUI
import TrailClient
import TrailMirror

/// The detail column: the Gallery, or the device canvas (or the state shown instead of it). A
/// function of the sidebar's selection: switching recreates the view, and the mirror's stream
/// lives in the workspace, which pauses when the view leaves. Sidebar and inspector are the other
/// columns of `MainWindowView`.
struct RootView: View {
    @Bindable var state: DesktopAppState
    let gallery: GalleryModel
    let navigation: InspectorNavigation
    /// Platforms left for later: their setup is not in the sidebar footer, so it cannot stand in for the gate.
    var skippedPlatforms: Set<DevicePlatform> = []

    var body: some View {
        detail
            // Floats over the canvas: a degraded runtime must never move or resize the mirror.
            .overlay(alignment: .top) {
                if !state.showsInstances, state.operability.showsDegradationBanner {
                    RuntimeOperabilityBannerView(
                        controller: state.operability,
                        perform: state.performOperabilityAction
                    )
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.2), value: state.operability.showsDegradationBanner)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .sheet(isPresented: Binding(
                get: { state.pairing.sheet != nil },
                set: { if !$0 { state.pairing.dismiss() } }
            )) {
                AndroidWifiPairingSheet(controller: state.pairing)
            }
            .errorAlert(error: state.presentedError) { state.presentedError = nil }
            .microphoneDriverConfirmation(
                Bindable(state).soundDriverChange, simulators: state.microphoneDriver.openSimulatorNames
            ) { change, restart in
                state.microphoneDriver.perform(change, restartSimulators: restart) { state.presentedError = $0 }
            }
    }

    /// The device's name, else the app's: a `Text`, so the fallback stays a localized key.
    private var deviceTitle: Text {
        state.workspace.map { Text(verbatim: $0.device.name) } ?? Text("app.title")
    }

    @ViewBuilder
    private var detail: some View {
        if state.showsGallery {
            GalleryContent(model: gallery, inspectorShown: $state.isCapturesInspectorShown)
        } else if state.showsInstances {
            InstanceWorkspace(state: state, board: state.instanceBoard, navigation: navigation)
        } else {
            deviceDetail
                .navigationTitle(deviceTitle)
                // The device's own items; the Gallery has its own toolbar.
                .toolbar { DeviceDetailToolbar(state: state) }
        }
    }

    /// D9: with no platform ready, the sidebar footer already says what to do, so the window shows
    /// the plain empty state instead of the gate's configuration guidance.
    private var gateYieldsToEmptyState: Bool {
        let setupPlatforms = [DevicePlatform.ios, .android].filter { !skippedPlatforms.contains($0) }
        return MainWindowEmptyState.gateYields(
            requiresConfiguration: state.operability.requiresConfiguration,
            isBlockedByNewerTrail: state.operability.isBlockedByNewerTrail,
            hasSetupFooterRow: !state.platformSetup.footerRowPlatforms(among: setupPlatforms).isEmpty
        )
    }

    /// No device exists: preparing the first one (a setup job is live) or how to get one.
    @ViewBuilder
    private var firstRunEmptyState: some View {
        switch MainWindowEmptyState(hasLiveSetupJob: !state.platformSetup.liveJobPlatforms.isEmpty) {
        case .preparing:
            ContentUnavailableView {
                Label("device.first_run.preparing_title", systemImage: "arrow.down.circle")
            } description: {
                Text("device.first_run.preparing_description")
            }
        case .noDevices:
            ContentUnavailableView {
                Label("device.first_run.none_title", symbol: "trail.no-device")
            } description: {
                Text("device.first_run.none_description")
            }
        }
    }

    @ViewBuilder
    private var deviceDetail: some View {
        if state.operability.requiresGate, !gateYieldsToEmptyState {
            RuntimeReadinessGateView(
                controller: state.operability,
                perform: state.performOperabilityAction
            )
        } else if let workspace = state.workspace, state.isDetached(workspace.device.id) {
            // Live in one place only: the system's notice, no shell (an empty dark shell reads
            // as a device that is off). Not inspected while away (the inspector says so).
            let deviceID = workspace.device.id
            ContentUnavailableView {
                Label("window.detached_title \(workspace.device.name)", symbol: "trail.detached-window")
            } description: {
                Text("window.detached_description")
            } actions: {
                Button("window.show_detached") { state.detachDevice(deviceID) }
                Button("window.attach_here") { state.attachDevice(deviceID) }
            }
        } else if let workspace = state.workspace {
            WorkspaceDetailView(workspace: workspace, state: state)
                .id(workspace.device.id)
        } else if state.catalogDevices.isEmpty {
            firstRunEmptyState
        } else {
            ContentUnavailableView(
                "device.none_selected_title",
                systemImage: "rectangle.and.hand.point.up.left",
                description: Text("device.none_selected_description")
            )
        }
    }
}

/// Over the mirror, as Device Hub: the device's own window (out and back, the picture-in-picture
/// pair), the device menu (⋯) and the inspector's toggle. Capture actions follow the live mirror.
struct DeviceDetailToolbar: ToolbarContent {
    let state: DesktopAppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some ToolbarContent {
        if let workspace = state.workspace, !state.isDetached(workspace.device.id), workspace.watchStream == nil {
            ToolbarItemGroup {
                DeviceImageButtons(workspace: workspace)
            }
            if workspace.device.supportsVideoCapture || workspace.isRecordingClip {
                ToolbarItem {
                    DeviceRecordButton(workspace: workspace)
                        .id(workspace.device.id)
                        .padding(.leading, 4)
                        .padding(.trailing, workspace.isRecordingClip ? 4 : 6)
                }
            }
            ToolbarSpacer(.fixed)
        }
        ToolbarItem {
            let detached = state.workspace.map { state.isDetached($0.device.id) } ?? false
            let title: LocalizedStringResource = detached ? "window.attach" : "window.detach"
            let help: LocalizedStringResource = detached ? "window.attach_help" : "window.detach_help"
            Button {
                toggleDetached()
            } label: {
                Label {
                    Text(title)
                } icon: {
                    Image(symbol: detached ? "trail.attach-window" : "trail.detach-window")
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace.magic(fallback: .downUp)))
                        .animation(reduceMotion ? nil : .default, value: detached)
                }
            }
            .help(Text(help))
            .disabled(state.workspace == nil)
        }
        if state.workspace?.device.isInstance != true {
            ToolbarItem {
                if let workspace = state.workspace {
                    DeviceActionsMenu(workspace: workspace) {
                        state.requestStopUsing(workspace.device.id, from: .canvas)
                    }
                } else {
                    Menu("input.more", systemImage: "ellipsis") {}
                        .menuIndicator(.hidden)
                        .help(Text("input.more_help"))
                        .disabled(true)
                }
            }
        }
    }

    /// The same item both ways: out to the device's own window, back to this one.
    private func toggleDetached() {
        guard let deviceID = state.workspace?.device.id else { return }
        if state.isDetached(deviceID) {
            state.attachDevice(deviceID)
        } else {
            state.detachDevice(deviceID)
        }
    }
}
