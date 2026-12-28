import SwiftUI
import TrailAppUI
import TrailMirror

/// What follows the shared device controls in the Desktop: what is kept of the screen
/// (Screenshot, Record, Captures). The pill takes the controls' glass namespace, so it morphs with
/// the shared ones; who else uses the device follows it in the canvas (`DeviceCanvas`).
struct DeviceCaptureControls: View {
    @Bindable var workspace: DeviceWorkspaceController
    let glass: Namespace.ID
    var instance: InstanceCard?
    var openCopy: (() -> Void)?
    @Environment(CaptureLibrary.self) private var captures
    @State private var recordModel = ClipRecordToolbarModel()

    var body: some View {
        capturePill
    }

    /// Screenshot and Record (a Clip: the dot grows into the recording pill), under the device in every
    /// window, so they are where the person looks wherever the device is. The gallery is the sidebar's
    /// Gallery item (and Window › Captures).
    private var capturePill: some View {
        ControlPill(glass: ("capture", glass)) {
            if let instance { InstanceRotateButton(item: instance, workspace: workspace) }
            if workspace.device.supportsScreenshot {
                Button("input.screenshot", symbol: "trail.screenshot") {
                    // Option asks where to save, as the menu's Save Screenshot As does.
                    workspace.captureScreenshot(askingWhere: NSEvent.modifierFlags.contains(.option))
                }
                .help(Text("input.screenshot_help"))
                .disabled(!workspace.acceptsInput)
            }

            if workspace.device.supportsVideoCapture || captures.isRecording(deviceID: workspace.device.id) {
                ClipRecordToolbarControl(model: recordModel, measuring: true)
            }
            if let openCopy {
                Button("instance.copy", systemImage: "plus.square.on.square", action: openCopy)
                    .help(Text("instance.copy"))
            }
        }
        .onAppear { syncRecording() }
        .onChange(of: RecordingStatus(
            recording: captures.isRecording(deviceID: workspace.device.id),
            startedAt: captures.recordingStartedAt(deviceID: workspace.device.id),
            enabled: workspace.device.supportsVideoCapture && captures.isAvailable && workspace.acceptsInput
        )) { _, _ in syncRecording() }
    }

    private struct RecordingStatus: Equatable {
        let recording: Bool
        let startedAt: Date?
        let enabled: Bool
    }

    /// Record follows this device's Clip, whoever started or stopped it (pill, menu, CLI, MCP).
    private func syncRecording() {
        let deviceID = workspace.device.id
        recordModel.isEnabled = workspace.device.supportsVideoCapture && captures.isAvailable && workspace.acceptsInput
        if let startedAt = captures.recordingStartedAt(deviceID: deviceID) { recordModel.startedAt = startedAt }
        recordModel.recording = captures.isRecording(deviceID: deviceID)
        recordModel.toggle = { [captures, workspace] in
            Task {
                if let error = await captures.toggleRecording(deviceID: deviceID) {
                    workspace.presentedError = error
                }
            }
        }
    }
}
