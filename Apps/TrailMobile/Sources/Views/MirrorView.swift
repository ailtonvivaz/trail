import SwiftUI
import TrailLogging
import TrailAppUI
import TrailMedia
import TrailMirror

/// One device's mirror: the shared device canvas, in this app's navigation with its toolbar, and
/// Full Screen (five fingers held, or ⋯ › Full Screen) when the device's screen has this display's
/// shape (study.md §4.2).
struct MirrorView: View {
    @Environment(MobileStore.self) private var store
    let device: RemoteDevice

    @Environment(\.fullScreenPresenter) private var fullScreenPresenter
    /// Whether Full Screen is on offer now; it never begins by itself.
    @State private var fullScreenEligibility = FullScreenEligibility(available: false, canStay: false)
    /// The mirror's screen in global coordinates: Full Screen grows out of it and back into it.
    @State private var screenFrame = CGRect.zero
    @State private var screenCornerRadius: CGFloat = 0
    /// Tells this mirror's appear and disappear apart from another's in the log.
    @State private var viewID = String(UUID().uuidString.prefix(8))
    /// Five fingers held recognized: the haptic's trigger (the menu's Full Screen has none).
    @State private var holdCount = 0
    private static let log = TrailLogger(.app, "mirror")

    /// The device's stream, fold, controllers and input (`MobileDeviceWorkspace`).
    private var workspace: MobileDeviceWorkspace { store.workspace(for: device) }

    var body: some View {
        GeometryReader { window in
            let windowSize = CGSize(
                width: window.size.width + window.safeAreaInsets.leading + window.safeAreaInsets.trailing,
                height: window.size.height + window.safeAreaInsets.top + window.safeAreaInsets.bottom
            )
            mirror
                .onChange(of: FullScreenEligibility(workspace: workspace, window: windowSize), initial: true) { _, eligibility in
                    fullScreenEligibility = eligibility
                    if !eligibility.canStay, isFullScreen { fullScreenPresenter?.dismiss() }
                }
        }
        .background { MobileMirrorVisibility(workspace: workspace) }
        .onAppear {
            Self.log.debug("Mirror appeared device=\(device.id.stringValue, privacy: .id) view=\(viewID, privacy: .id)")
        }
        .onDisappear {
            Self.log.debug("Mirror disappeared device=\(device.id.stringValue, privacy: .id) view=\(viewID, privacy: .id)")
        }
        // The shell comes from the Mac each time the mirror shows the device, and again when
        // the device starts or stops or folds differently.
        .task(id: FrameRequest(deviceID: device.id, isActive: device.isActive, pose: workspace.flatPose)) {
            workspace.refreshFrame()
        }
        // Five fingers held still for about a second enter Full Screen; ⋯ › Full Screen does the
        // same. The device's touch is cancelled when it fires. Off while Full Screen covers this
        // window: its own recognizer leaves.
        .fiveFingerHold(enabled: fullScreenEligibility.available && !isFullScreen) {
            workspace.cancelPointerForGesture()
            holdCount += 1
            enterFullScreen()
        }
        .mobileHaptic(trigger: holdCount) { _, _ in MobileFeedback.gesture }
        .mobileHaptic(trigger: workspace.presence.touchWarningCount) { _, _ in
            isFullScreen ? nil : MobileFeedback.blocked
        }
        .mobileHaptic(trigger: workspace.keyCount) { _, _ in MobileFeedback.key }
        .mobileHaptic(trigger: workspace.presence.nudgeCount) { _, new in new > 0 ? MobileFeedback.blocked : nil }
        #if DEBUG
        // Debug launch argument `-TrailMobileFullScreenDemo YES`: enters Full Screen after 1.5 s
        // and leaves 3 s later, so the transition can be recorded without touching the device.
        // `-TrailMobilePresent fullScreen` enters the same way and stays.
        .task {
            let stays = store.debugPresentation == .fullScreen
            guard stays || UserDefaults.standard.bool(forKey: "TrailMobileFullScreenDemo") else { return }
            try? await Task.sleep(for: .seconds(1.5))
            fullScreenPresenter?.present(device.id, from: screenFrame, cornerRadius: screenCornerRadius)
            guard !stays else { return }
            try? await Task.sleep(for: .seconds(3))
            fullScreenPresenter?.dismiss()
        }
        #endif
    }

    /// The shared canvas (`DeviceCanvas`), the same as Trail Desktop's: shell, mirror, notices,
    /// status pill, cable notice and pills. This client adds who else controls the device, a finger
    /// as input and the sample screen (`MobileCanvasSlots`).
    private var mirror: some View {
        DeviceCanvas(
            model: workspace,
            slots: MobileCanvasSlots(workspace: workspace) { frame, cornerRadius in
                screenFrame = frame
                screenCornerRadius = cornerRadius
                fullScreenPresenter?.updateSource(device.id, to: frame, cornerRadius: cornerRadius)
            },
            // The agents' icon belongs to the Desktop's app pill, which this app has not; the
            // ring around the device still says another client uses it.
            showsPresencePill: false
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { workspace.mirrorArea = $0 }
        .background(Color(uiColor: .systemBackground))
        .navigationTitle(Text(verbatim: device.name))
        // The list does not say which Mac a device is on: its title does.
        .navigationSubtitle(Text(verbatim: store.hostName(of: device) ?? ""))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .animation(.smooth, value: workspace.flatPose)
    }

    private struct FrameRequest: Hashable {
        let deviceID: RemoteDevice.ID
        let isActive: Bool
        let pose: FoldPoseName
    }

    private var isFullScreen: Bool { fullScreenPresenter?.isPresenting(device.id) ?? false }

    private func enterFullScreen() {
        guard fullScreenEligibility.available else { return }
        fullScreenPresenter?.present(device.id, from: screenFrame, cornerRadius: screenCornerRadius)
    }

    // MARK: - Toolbar

    /// The main window shows a detached device's notice, never its mirror: a mirror of a
    /// detached device is its own window, which brings it back instead (`window.attach`).
    private var isDetachedWindow: Bool { store.detachedDeviceIDs.contains(device.id) }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            // One capsule with ⋯, as on Trail Desktop: detach here, bring back in its own window.
            if isDetachedWindow {
                AttachDeviceButton(device: device)
            } else {
                DetachDeviceButton(device: device)
            }
            Menu("input.more", systemImage: "ellipsis") {
                Button("input.shake", systemImage: "iphone.radiowaves.left.and.right") { workspace.shake() }
                    .disabled(!workspace.controls.acceptsInput)
                Divider()
                Button("mirror.full_screen", systemImage: "arrow.up.left.and.arrow.down.right") {
                    enterFullScreen()
                }
                .disabled(!fullScreenEligibility.available)
                Divider()
                DeviceActions(device: device)
            }
        }
    }
}

/// When the mirror offers Full Screen (five fingers held or ⋯ › Full Screen; it never begins by
/// itself): a live, usable device that does not fold. A screen of another shape than this display
/// fits it, with black around.
struct FullScreenEligibility: Equatable {
    /// Full Screen may begin now.
    let available: Bool
    /// Full Screen may continue (another client taking control or the link dropping ends it).
    let canStay: Bool


    @MainActor
    init(workspace: MobileDeviceWorkspace, window: CGSize) {
        let canStay = Self.canEnter(workspace: workspace)
        self.canStay = canStay
        available = canStay
    }

    init(available: Bool, canStay: Bool) {
        self.available = available
        self.canStay = canStay
    }

    /// A foldable mirrored here never goes Full Screen: its screen is the 3D fold, which a flat
    /// display cannot show 1:1 (only a foldable client could, following its own
    /// hinge).
    @MainActor
    static func canEnter(workspace: MobileDeviceWorkspace) -> Bool {
        let device = workspace.device
        return device.isHostUp && workspace.link == .live
            && ((device.isActive && device.heldByOtherTrail == nil) || workspace.watchedTrailName != nil)
            && !workspace.folds
    }

}
