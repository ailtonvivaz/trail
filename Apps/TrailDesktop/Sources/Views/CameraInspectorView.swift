import AppKit
import SwiftUI
import UniformTypeIdentifiers
import TrailMirror

/// Camera: makes the selected app see an image, a video or a Mac camera instead of the device's
/// camera. One switch, the source, the preview with the code read in it. Choosing applies it (no
/// Apply step) and problems show only when they happen, in one line with the action that fixes it.
struct CameraInspectorView: View {
    @Bindable var controller: CameraController
    @Bindable var hostCameraController: HostCameraController
    let applicationID: String?
    /// The selected app's display name, for "Live in Sample"; the bundle ID when it has none.
    let applicationName: String?
    let platform: DesktopDevicePlatform
    /// The last app lifecycle answer: a relaunch or quit is when the app reopens its camera.
    let applicationLifecycleFeedback: ApplicationLifecycleFeedback?
    let isApplicationBusy: Bool
    var showApplications: (() -> Void)?
    var confirmColdBoot: () -> Void
    var reopenApplication: () -> Void
    @State private var isChoosingFile = false
    @State private var qrText = ""
    /// The live preview layer drew a frame: the still that stood in for it steps aside.
    @State private var liveDrawn = false

    var body: some View {
        content
            .fileImporter(
                isPresented: $isChoosingFile,
                allowedContentTypes: allowedContentTypes,
                allowsMultipleSelection: false
            ) { result in
                controller.completeFileImport(result)
            }
            .onAppear {
                if !controller.isInstance { hostCameraController.activate() }
                controller.startHealthWatch()
            }
            .onDisappear {
                qrText = ""
                controller.stopHealthWatch()
            }
            .onChange(of: ObjectIdentifier(controller)) { qrText = "" }
            .onChange(of: controller.isMutating) { _, busy in
                if !busy, controller.lastMutation?.committed == true { qrText = "" }
            }
            // The watch follows the daemon's pushed Camera state while the tab is visible; a load
            // that cancelled it (app or device change) starts it again once ready.
            .onChange(of: controller.runtime?.state) { _, _ in controller.startHealthWatch() }
            .onChange(of: hostCameraController.catalog?.authorization, initial: true) { _, authorization in
                guard !controller.isInstance else { return }
                controller.hostCameraAuthorizationChanged(
                    to: authorization,
                    defaultWebcamID: hostCameraController.defaultDeviceID
                )
            }
            .onChange(of: applicationLifecycleFeedback) { _, feedback in
                guard case let .succeeded(_, operation) = feedback,
                      [.relaunch, .launch, .terminate].contains(operation)
                else { return }
                controller.applicationReopened()
            }
            // Coming back from System Settings, where the grant may have been given or taken away:
            // macOS sends no notification for it, so the person's return is the receipt. The daemon
            // looks at the grant once and pushes the change on the topic, whatever state shows now.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if !controller.isInstance { hostCameraController.grantMayHaveChanged() }
            }
            .errorAlert(error: controller.presentedError) { controller.presentedError = nil }
            .confirmationDialog(
                "camera.cold_boot.confirm.title",
                isPresented: coldBootConfirmationBinding,
                titleVisibility: .visible
            ) {
                Button("camera.cold_boot.confirm.action", role: .destructive) {
                    confirmColdBoot()
                }
                Button("action.cancel", role: .cancel) {
                    controller.cancelColdBootConfirmation()
                }
            } message: {
                Text("camera.cold_boot.confirm.description")
            }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.presentationState {
        case .inactive:
            ContentUnavailableView {
                Label("camera.inactive", symbol: "trail.camera")
            }
        case .loading:
            ContentUnavailableView {
                Label("camera.loading", symbol: "trail.camera")
            } actions: {
                ProgressView()
                    .controlSize(.small)
            }
        case let .unavailable(error):
            ContentUnavailableView {
                Label("capability.unavailable", symbol: "trail.camera-unavailable")
            } description: {
                Text(error.localizationKey)
            }
        case let .failed(error):
            ContentUnavailableView {
                Label("camera.failed", symbol: "trail.warning")
            } description: {
                Text(error.localizationKey)
            }
        case .ready:
            if applicationID == nil {
                ContentUnavailableView {
                    Label("camera.requires_application", symbol: "trail.no-app")
                } description: {
                    Text("camera.requires_application_description")
                } actions: {
                    if let showApplications {
                        Button("camera.open_applications", action: showApplications)
                    }
                }
            } else {
                form(CameraTabState(
                    controller: controller,
                    hostCameraController: hostCameraController
                ))
            }
        }
    }

    private func form(_ state: CameraTabState) -> some View {
        Form {
            Section {
                if controller.supportsClear {
                    PendingToggle(
                        isOn: controller.isReplacing,
                        pending: controller.isMutating ? controller.isReplacing : nil,
                        set: { controller.setReplacing($0) }
                    ) {
                        Text(controller.isInstance ? LocalizedStringResource("instance.camera.title") : "camera.toggle")
                    }
                    .disabled(controller.isMutating)
                }
                if controller.isReplacing {
                    sourceRows(state)
                }
            } footer: {
                if controller.isInstance {
                    if !controller.isReplacing { Text("instance.camera.off") }
                } else {
                    notice(state)
                }
            }

            if let hasCode = controller.runtime?.hasQRCode {
                qrSection(hasCode: hasCode)
            }
            if controller.isReplacing && !controller.isInstance {
                Section {
                    preview(state)
                    if let codes = state.codes {
                        ForEach(codes) { code in
                            CameraCodeRow(code: code.payload)
                        }
                    }
                } header: {
                    Text("camera.preview.title")
                } footer: {
                    previewFooter(state)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func qrSection(hasCode: Bool) -> some View {
        let valid = !qrText.isEmpty && qrText.utf8.count <= 256 && !qrText.utf8.contains(0)
        return Section {
            HStack {
                TextField("instance.camera.text", text: $qrText)
                    .onSubmit { if valid { controller.applyTestSource(qr: qrText) } }
                Button("instance.camera.apply") { controller.applyTestSource(qr: qrText) }
                    .disabled(!valid)
            }
            if hasCode {
                Button("instance.camera.remove") { controller.applyTestSource() }
            }
        } header: {
            Text("instance.camera.qr")
        } footer: {
            if qrText.utf8.count > 256 {
                Text("instance.camera.size")
            } else {
                Text("instance.camera.help")
            }
        }
        .disabled(controller.isMutating)
    }

    // MARK: Source

    @ViewBuilder
    private func sourceRows(_ state: CameraTabState) -> some View {
        if let description = controller.description, !description.supportedSources.isEmpty {
            Picker("camera.source", selection: Binding(
                get: { controller.selectedSourceKind },
                set: { controller.selectSourceKind($0) }
            )) {
                ForEach(description.supportedSources) { source in
                    Label {
                        Text(source.title)
                    } icon: {
                        Image(symbol: source.systemImage)
                    }
                    .tag(source)
                }
            }
            .disabled(controller.isMutating)
            if controller.selectedSourceKind == .webcam {
                webcamRows(state)
            } else if controller.selectedSourceKind.isFileSource {
                fileRow(state)
            }
            // Only where the fit changes what the app sees: the Android Emulator crops a webcam
            // itself, so there Webcam has no fit to choose.
            if controller.selectedSourceTakesFit {
                Picker("camera.fit", selection: Binding(
                    get: { controller.fit },
                    set: { controller.chooseFit($0) }
                )) {
                    ForEach(DesktopCameraSourceFit.allCases) { fit in
                        Text(fit.title).tag(fit)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(!state.hasSource || controller.isMutating)
            }
            // Only where the platform can flip the kind: the Android Emulator cannot, so there no
            // kind has a mirror to choose.
            if controller.selectedSourceTakesMirror {
                Toggle("camera.mirror", isOn: Binding(
                    get: { controller.mirror },
                    set: { controller.chooseMirror($0) }
                ))
                .disabled(!state.hasSource || controller.isMutating)
            }
        } else {
            Label("camera.sources.empty", symbol: "trail.camera-unavailable")
                .foregroundStyle(.secondary)
        }
    }

    /// The Mac's cameras. Without permission, the Camera row itself becomes the permission action
    /// instead of showing a disabled "None" menu plus a second cramped row below.
    @ViewBuilder
    private func webcamRows(_ state: CameraTabState) -> some View {
        switch hostCameraController.presentationState {
        case .inactive, .loading:
            LabeledContent("camera.webcam") {
                ProgressView().controlSize(.small)
            }
        case let .failed(error):
            LabeledContent {
                EmptyView()
            } label: {
                Label { Text(error.localizationKey) } icon: { Image(symbol: "trail.warning") }
                    .foregroundStyle(.secondary)
            }
        case .notDetermined:
            LabeledContent("camera.webcam") {
                Button("camera.host_catalog.authorization.request", action: hostCameraController.requestAccess)
                    .disabled(hostCameraController.isRequestingAccess || controller.isMutating)
            }
        case .denied:
            LabeledContent("camera.webcam") {
                Button("camera.host_catalog.authorization.open_settings", action: openCameraPrivacySettings)
            }
        case .restricted:
            LabeledContent("camera.webcam") {
                Text("camera.host_catalog.authorization.restricted.short")
                    .foregroundStyle(.secondary)
            }
        case .authorized, .notApplicable:
            let devices = hostCameraController.visibleDevices
            if devices.isEmpty {
                LabeledContent("camera.webcam") {
                    Text("camera.host_catalog.empty").foregroundStyle(.secondary)
                }
            } else {
                // The whole row is the menu and its value is the camera.
                Picker("camera.webcam", selection: Binding(
                    get: { state.pickerWebcamID },
                    set: { id in
                        guard !id.isEmpty else { return }
                        hostCameraController.selectDevice(id: id)
                        controller.chooseWebcam(id: id)
                    }
                )) {
                    if state.pickerWebcamID.isEmpty {
                        Text("camera.webcam.none").tag("")
                    }
                    ForEach(devices) { device in
                        Group {
                            if device.supported {
                                Text(verbatim: device.name)
                            } else {
                                Text("camera.webcam.option.unsupported \(device.name)")
                            }
                        }
                        .tag(device.id)
                        .disabled(!state.isWebcamUsable || !device.supported)
                    }
                }
                .disabled(controller.isMutating)
            }
        }
    }

    /// File for image/video: the name (middle-truncated) and one button, Choose… or Change….
    private func fileRow(_ state: CameraTabState) -> some View {
        let missing = state.issue == .fileMissing
        return HStack(spacing: 8) {
            Text("camera.file")
                .layoutPriority(1)
            Spacer(minLength: 8)
            if let url = controller.selectedFileURL {
                Text(verbatim: url.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .strikethrough(missing)
                    .foregroundStyle(missing ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .help(Text(verbatim: url.path))
                    .contextMenu {
                        Button("camera.file.show_in_finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                        .disabled(missing)
                        Button("camera.file.copy_path") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.path, forType: .string)
                        }
                    }
            } else {
                Text("camera.file.none").foregroundStyle(.tertiary)
            }
            Button(controller.selectedFileURL == nil || missing
                ? LocalizedStringResource("camera.choose_file")
                : LocalizedStringResource("camera.file.change")) {
                isChoosingFile = true
            }
            .disabled(controller.isMutating)
            .fixedSize()
            .layoutPriority(1)
        }
    }

    // MARK: Preview

    private var displayAppName: String {
        applicationName ?? applicationID ?? ""
    }

    /// Whether there is an actual visual frame (live player/webcam or captured still) to render
    /// behind the preview card. In standby, a Mac webcam stays off so the hardware camera light
    /// never turns on until the target app opens its capture session.
    private func showsVisualFrame(_ state: CameraTabState, live: CameraLivePreviewSource?) -> Bool {
        guard state.hasSource else { return false }
        if controller.selectedSourceKind == .webcam {
            return state.phase == .streaming && live != nil
        }
        return live != nil || controller.preview != nil
    }

    private func preview(_ state: CameraTabState) -> some View {
        let live = state.hasSource ? livePreviewSource(state) : nil
        let overlay = previewStateOverlay(state)
        let hasFrame = showsVisualFrame(state, live: live)
        let dimPicture = hasFrame && (state.phase != .streaming || overlay != nil)
        return ZStack {
            Rectangle().fill(.black.opacity(0.85))
            if hasFrame {
                Group {
                    if let live {
                        ZStack {
                            // The first frame Trail read stands in until the player draws, then the
                            // live picture replaces it: never both at once.
                            if let preview = controller.preview, !liveDrawn {
                                CameraPreviewView(preview: preview)
                            }
                            CameraLivePreviewView(source: live, onDrawingChange: { liveDrawn = $0 })
                                .accessibilityLabel(Text("camera.preview.image"))
                        }
                    } else if let preview = controller.preview {
                        CameraPreviewView(preview: preview)
                    }
                }
                .saturation(dimPicture ? 0.25 : 1)
                .opacity(dimPicture ? (overlay != nil ? 0.45 : 0.78) : 1)
            } else if overlay == nil {
                if controller.description?.previewOrigin == nil {
                    overlayView(CameraPreviewOverlay(
                        symbol: "trail.protected-screen",
                        tint: .white.opacity(0.75),
                        title: "camera.placeholder.no_preview"
                    ))
                } else if controller.isCapturingPreview || controller.isMutating {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    overlayView(CameraPreviewOverlay(
                        symbol: "trail.image",
                        tint: .white.opacity(0.75),
                        title: "camera.preview.empty"
                    ))
                }
            }

            if controller.isMutating, state.hasSource {
                Rectangle().fill(.black.opacity(0.6))
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text("camera.preview.applying")
                        .font(.caption)
                        .foregroundStyle(.white)
                }
            } else if let overlay {
                if hasFrame {
                    Rectangle().fill(.black.opacity(0.55))
                }
                overlayView(overlay)
            }
        }
        .modifier(CameraPreviewCardSize(aspectRatio: hasFrame ? previewAspectRatio(state, live: live) : nil))
        .clipShape(.rect(cornerRadius: 8))
        .animation(.snappy(duration: 0.2), value: controller.isMutating)
        .overlay(alignment: .topLeading) {
            if state.phase == .streaming, overlay == nil, !controller.isMutating, hasFrame {
                CameraLiveChip().padding(8)
            }
        }
        .contextMenu {
            if state.issue == .stalled, controller.canRestartRuntime {
                Button("camera.runtime.restart", action: controller.restartRuntime)
            }
        }
        .frame(maxWidth: .infinity)
        .animation(.smooth(duration: 0.25), value: controller.fit)
        .animation(.smooth(duration: 0.25), value: state.phase)
    }

    private func overlayView(_ overlay: CameraPreviewOverlay) -> some View {
        VStack(spacing: 8) {
            Image(symbol: overlay.symbol)
                .font(.title2)
                .foregroundStyle(overlay.tint)
                .accessibilityHidden(true)
            Text(overlay.title)
                .font(.callout.weight(.medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            if let message = overlay.message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
            }
            if let actionTitle = overlay.actionTitle, let action = overlay.action {
                Button(actionTitle, action: action)
                    .controlSize(.small)
                    .disabled(overlay.actionDisabled)
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, 16)
    }

    /// Single source of truth for non-live status, explanation and recovery action inside the
    /// preview card. Returns `nil` when actively streaming or when an image/video frame sits in
    /// unobstructed standby (so the person can inspect Fit and Mirror).
    private func previewStateOverlay(_ state: CameraTabState) -> CameraPreviewOverlay? {
        let appName = displayAppName
        if controller.selectedSourceKind == .webcam {
            switch hostCameraController.presentationState {
            case .notDetermined:
                return CameraPreviewOverlay(
                    symbol: "trail.permissions",
                    tint: .white.opacity(0.85),
                    title: "camera.preview.access.title",
                    message: "camera.host_catalog.authorization.not_determined.description",
                    actionTitle: "camera.host_catalog.authorization.request",
                    action: hostCameraController.requestAccess,
                    actionDisabled: hostCameraController.isRequestingAccess || controller.isMutating
                )
            case .denied:
                return CameraPreviewOverlay(
                    symbol: "trail.camera-off",
                    tint: .white.opacity(0.85),
                    title: "camera.placeholder.no_access",
                    message: "camera.host_catalog.authorization.denied.description",
                    actionTitle: "camera.host_catalog.authorization.open_settings",
                    action: openCameraPrivacySettings
                )
            case .restricted:
                return CameraPreviewOverlay(
                    symbol: "trail.camera-off",
                    tint: .white.opacity(0.85),
                    title: "camera.placeholder.blocked",
                    message: "camera.host_catalog.authorization.restricted.description"
                )
            case .authorized, .notApplicable, .inactive, .loading, .failed:
                break
            }
        }
        if state.issue == .disconnected {
            return CameraPreviewOverlay(
                symbol: "trail.usb-off",
                tint: .red,
                title: "camera.preview.disconnected.title",
                message: "camera.notice.disconnected"
            )
        }
        if state.issue == .fileMissing, let url = controller.selectedFileURL {
            return CameraPreviewOverlay(
                symbol: "questionmark.folder",
                tint: .red,
                title: "camera.preview.file_missing.title",
                message: "camera.notice.file_missing \(url.lastPathComponent) \(url.deletingLastPathComponent().path)",
                actionTitle: "camera.choose_file",
                action: { isChoosingFile = true },
                actionDisabled: controller.isMutating
            )
        }
        if !state.hasSource {
            switch controller.selectedSourceKind {
            case .pattern, .blue, .red: return nil
            case .webcam:
                if hostCameraController.presentationState == .authorized,
                   hostCameraController.visibleDevices.isEmpty
                {
                    return CameraPreviewOverlay(
                        symbol: "video.slash",
                        tint: .white.opacity(0.8),
                        title: "camera.placeholder.no_cameras"
                    )
                }
                return CameraPreviewOverlay(
                    symbol: "trail.webcam",
                    tint: .white.opacity(0.8),
                    title: "camera.subtitle.choose_camera"
                )
            case .image, .video:
                return CameraPreviewOverlay(
                    symbol: controller.selectedSourceKind.systemImage,
                    tint: .white.opacity(0.8),
                    title: controller.selectedSourceKind == .video
                        ? LocalizedStringResource("camera.subtitle.choose_video")
                        : "camera.subtitle.choose_image",
                    actionTitle: "camera.choose_file",
                    action: { isChoosingFile = true },
                    actionDisabled: controller.isMutating
                )
            }
        }
        if state.issue == .coldBoot {
            let canRestart = controller.canRequestColdBoot
            let actionTitle: LocalizedStringResource? = canRestart ? "camera.cold_boot.restart_device" : nil
            let action: (() -> Void)? = canRestart ? { controller.requestColdBootConfirmation() } : nil
            return CameraPreviewOverlay(
                symbol: "trail.restart",
                tint: .orange,
                title: "camera.preview.cold_boot.title",
                message: "camera.notice.cold_boot",
                actionTitle: actionTitle,
                action: action,
                actionDisabled: !canRestart
            )
        }
        if state.issue == .stalled {
            let restartTitle: LocalizedStringResource?
            let restartAction: (() -> Void)?
            if controller.canRestartRuntime {
                restartTitle = "camera.runtime.restart"
                restartAction = { controller.restartRuntime() }
            } else if controller.canRequestColdBoot {
                restartTitle = "camera.cold_boot.restart_device"
                restartAction = { controller.requestColdBootConfirmation() }
            } else {
                restartTitle = nil
                restartAction = nil
            }
            return CameraPreviewOverlay(
                symbol: "trail.critical",
                tint: .red,
                title: "camera.preview.stalled.title",
                message: "camera.notice.stalled",
                actionTitle: restartTitle,
                action: restartAction,
                actionDisabled: controller.isMutating
            )
        }
        if state.phase == .pending {
            let pendingMessage: LocalizedStringResource = controller.isAwaitingAppRelaunch
                ? "camera.preview.reopen.message"
                : "camera.notice.pending"
            return CameraPreviewOverlay(
                symbol: "trail.restart",
                tint: .orange,
                title: "camera.preview.reopen.title \(appName)",
                message: pendingMessage,
                actionTitle: "camera.notice.reopen_app",
                action: reopenApplication,
                actionDisabled: isApplicationBusy || controller.isRefreshing
            )
        }
        if controller.selectedSourceKind == .webcam, state.phase == .waitingApp {
            return CameraPreviewOverlay(
                symbol: "trail.webcam",
                tint: .white.opacity(0.8),
                title: "camera.preview.waiting.title \(appName)",
                message: "camera.preview.waiting.webcam_message"
            )
        }
        if controller.selectedSourceKind == .webcam, state.phase == .appClosed {
            return CameraPreviewOverlay(
                symbol: "trail.webcam",
                tint: .white.opacity(0.8),
                title: "camera.preview.app_closed.title \(appName)",
                message: "camera.preview.app_closed.webcam_message"
            )
        }
        return nil
    }

    /// A video or a Mac camera is a live source: the card plays the same source here, shaped like
    /// the frame the app receives. A Mac webcam preview starts ONLY while the target app is
    /// actively capturing (`.streaming`), so Desktop never lights up the Mac's camera LED while
    /// waiting for the app. An image is a still: the frame Trail produced is its preview.
    private func livePreviewSource(_ state: CameraTabState) -> CameraLivePreviewSource? {
        guard let source = controller.runtimeSource,
              source.kind == controller.selectedSourceKind,
              let frame = controller.description?.frame
        else { return nil }
        switch source.kind {
        case .video:
            guard let path = source.path else { return nil }
            return .video(URL(fileURLWithPath: path), fit: source.fit, mirror: source.mirror, frame: frame)
        case .webcam:
            guard state.phase == .streaming,
                  state.issue != .stalled,
                  state.issue != .disconnected,
                  hostCameraController.presentationState == .authorized,
                  let id = source.webcamID
            else { return nil }
            return platform == .android
                ? .emulatorWebcam(id: id, frame: frame)
                : .simulatorWebcam(id: id, fit: source.fit, mirror: source.mirror, frame: frame)
        case .image, .pattern, .blue, .red:
            return nil
        }
    }

    /// The card takes the shape of the whole frame the app receives (the sensor, not the screen):
    /// from the frame geometry for a live preview, from the preview frame otherwise.
    private func previewAspectRatio(_ state: CameraTabState, live: CameraLivePreviewSource?) -> CGFloat? {
        guard state.hasSource else { return nil }
        if live != nil, let frame = controller.description?.frame {
            return frame.aspectRatio
        }
        return controller.preview?.aspectRatio
    }

    /// Warnings and unobstructed standby footer under the preview card.
    @ViewBuilder
    private func previewFooter(_ state: CameraTabState) -> some View {
        let live = state.hasSource ? livePreviewSource(state) : nil
        let hasFrame = showsVisualFrame(state, live: live)
        let overlay = previewStateOverlay(state)
        let appName = displayAppName
        if hasFrame, overlay == nil, state.phase == .waitingApp {
            Text("camera.preview.footer.waiting \(appName)")
        } else if hasFrame, overlay == nil, state.phase == .appClosed {
            Text("camera.preview.footer.app_closed \(appName)")
        }
        if state.hasSource {
            ForEach(controller.sourceWarnings.indices, id: \.self) { index in
                let warning = controller.sourceWarnings[index]
                Label {
                    Text(warning.warningTitle)
                } icon: {
                    Image(symbol: "trail.warning-fill").foregroundStyle(.yellow)
                }
                .help(Text(verbatim: warning.message))
            }
        }
    }

    // MARK: Notice

    /// Only shown when the preview card is collapsed (switch off / stopping). All active states
    /// and actions live inside the preview card.
    @ViewBuilder
    private func notice(_ state: CameraTabState) -> some View {
        if state.phase == .stopping, controller.isClearAwaitingColdBoot {
            VStack(alignment: .leading, spacing: 6) {
                Label("camera.notice.clear_cold_boot", symbol: "trail.restart")
                    .foregroundStyle(.orange)
                Button("camera.cold_boot.restart_device", action: controller.requestColdBootConfirmation)
                    .controlSize(.small)
                    .disabled(!controller.canRequestColdBoot)
            }
        } else if state.phase == .stopping {
            VStack(alignment: .leading, spacing: 6) {
                Text("camera.notice.stopping")
                Button("camera.notice.reopen_app", action: reopenApplication)
                    .controlSize(.small)
                    .disabled(isApplicationBusy || controller.isRefreshing)
            }
        } else if !controller.isReplacing {
            Text(offNotice)
        }
    }

    private var offNotice: LocalizedStringResource {
        platform == .android ? "camera.notice.off.emulator" : "camera.notice.off.simulator"
    }

    // MARK: Helpers

    private func openCameraPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") else {
            DesktopLog.application.error("Camera privacy settings URL is malformed")
            return
        }
        NSWorkspace.shared.open(url)
    }

    private var coldBootConfirmationBinding: Binding<Bool> {
        Binding(
            get: { controller.coldBootRequest != nil },
            set: { isPresented in
                if !isPresented {
                    controller.cancelColdBootConfirmation()
                }
            }
        )
    }

    private var allowedContentTypes: [UTType] {
        switch controller.selectedSourceKind {
        case .image: controller.isInstance ? [.png, .jpeg] : [.image]
        case .video: [.movie]
        case .webcam, .pattern, .blue, .red: [.data]
        }
    }
}

// MARK: - State

/// Where the replacement is, as the tab shows it.
enum CameraPhase: Hashable {
    case off
    case pending
    case waitingApp
    case streaming
    case appClosed
    case stopping
}

/// Problems shown only when they happen, in place of a Diagnostics section. Ordered by which one
/// the tab names first.
enum CameraIssue: Hashable {
    case none
    /// The chosen Mac camera went away.
    case disconnected
    /// The chosen file was moved or deleted after it was picked.
    case fileMissing
    /// The producer stopped sending frames (health check or failed runtime).
    case stalled
    /// The pending source applies only after an approved device restart.
    case coldBoot
    /// `describe()` warns the source does not reach something the app uses.
    case uncovered
}

/// The tab's reading of the controllers, computed once per render.
@MainActor
struct CameraTabState {
    let phase: CameraPhase
    let issue: CameraIssue
    let hasSource: Bool
    let isWebcamUsable: Bool
    /// The camera the picker shows; empty for none (no access, nothing chosen, or gone).
    let pickerWebcamID: String
    /// Codes read in the live frame, when there are any to show.
    let codes: [DesktopCameraCode]?

    init(controller: CameraController, hostCameraController: HostCameraController) {
        phase = Self.phase(of: controller)

        isWebcamUsable = hostCameraController.presentationState == .authorized
        let disconnected = controller.isWebcamDisconnected(in: hostCameraController.catalog)
        let fileMissing = controller.isSelectedFileMissing
        issue = if controller.selectedSourceKind == .webcam && disconnected {
            .disconnected
        } else if fileMissing {
            .fileMissing
        } else if controller.isProducerStalled {
            .stalled
        } else if controller.needsColdBoot {
            .coldBoot
        } else if !controller.sourceWarnings.isEmpty {
            .uncovered
        } else {
            .none
        }

        let visibleIDs = Set(hostCameraController.visibleDevices.map(\.id))
        if isWebcamUsable, let id = controller.selectedWebcamID, visibleIDs.contains(id) {
            pickerWebcamID = id
        } else {
            pickerWebcamID = ""
        }

        hasSource = switch controller.selectedSourceKind {
        case .webcam: isWebcamUsable && !pickerWebcamID.isEmpty && !disconnected
        case .image, .video: controller.selectedFileURL != nil && !fileMissing
        case .pattern, .blue, .red: controller.runtime?.state == .active
        }

        if phase == .streaming || (phase == .waitingApp && controller.selectedSourceKind == .image),
           issue == .none || issue == .uncovered,
           case let .known(codes) = controller.codesState,
           !codes.isEmpty
        {
            self.codes = codes
        } else {
            codes = nil
        }
    }

    private static func phase(of controller: CameraController) -> CameraPhase {
        if controller.isStopping || (controller.isClearAwaitingColdBoot && !controller.isReplacing) {
            return .stopping
        }
        return switch controller.runtime?.state {
        case .active:
            switch controller.runtime?.captureState {
            case .waiting: .waitingApp
            case .closed: .appClosed
            case .streaming, nil: .streaming
            }
        case .pending: .pending
        case .off, .failed, nil: .off
        }
    }
}

// MARK: - Pieces

private struct CameraPreviewOverlay {
    let symbol: String
    let tint: Color
    let title: LocalizedStringResource
    var message: LocalizedStringResource? = nil
    var actionTitle: LocalizedStringResource? = nil
    var action: (() -> Void)? = nil
    var actionDisabled = false
}

/// Single subtle badge shown only while frames are actively streaming.
struct CameraLiveChip: View {
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(Color.green).frame(width: 7, height: 7)
            Text("camera.status.live")
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .foregroundStyle(.white)
        .background(.black.opacity(0.58), in: .capsule)
    }
}

/// A decoded code with copy.
struct CameraCodeRow: View {
    let code: String

    var body: some View {
        HStack(spacing: 8) {
            Image(symbol: "trail.qr-code")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text(verbatim: code)
                .font(.callout.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 4)
            Button("camera.code.copy", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(Text("camera.code.copy.help"))
        }
    }
}

/// The preview card takes the shape of what the app shows (a portrait 3:4 on the Android Emulator,
/// the frame itself elsewhere) across the tab's whole width. With no picture it keeps a fixed
/// placeholder height.
private struct CameraPreviewCardSize: ViewModifier {
    static let placeholderHeight: CGFloat = 220

    let aspectRatio: CGFloat?

    func body(content: Content) -> some View {
        if let aspectRatio, aspectRatio > 0 {
            // The tab's whole width, its height from the shape (like the gallery's preview); the
            // rounded clip and the chips sit on the picture itself.
            content
                .frame(maxWidth: .infinity)
                .aspectRatio(aspectRatio, contentMode: .fit)
        } else {
            content
                .frame(maxWidth: .infinity)
                .frame(height: Self.placeholderHeight)
        }
    }
}
