import SwiftUI
import TrailAppUI
import TrailMirror

/// The toolbar and the compact window menu use the same actions and availability.
struct DeviceCaptureControls: View {
    let workspace: DeviceWorkspaceController
    var menu = false

    var body: some View {
        DeviceImageButtons(workspace: workspace)
        if workspace.device.supportsVideoCapture || workspace.isRecordingClip {
            recordingControls
        }
    }

    @ViewBuilder private var recordingControls: some View {
        if menu || workspace.isRecordingClip {
            let title: LocalizedStringResource = workspace.isRecordingClip ? "command.stop_recording" : "command.record_screen"
            Button {
                workspace.toggleClip()
            } label: {
                Label {
                    Text(title)
                } icon: {
                    Image(symbol: workspace.isRecordingClip ? "trail.stop" : "trail.record")
                        .foregroundStyle(workspace.isRecordingClip ? Color.red : Color.primary)
                }
            }
            .help(Text(title))
            .disabled(!workspace.canToggleClip)
        } else {
            DeviceRecordButton(workspace: workspace)
                .frame(width: 30, height: 30)
        }
    }
}

struct DeviceImageButtons: View {
    let workspace: DeviceWorkspaceController

    var body: some View {
        if workspace.device.supportsScreenshot {
            Button("input.screenshot", symbol: "trail.screenshot") {
                workspace.captureScreenshot(askingWhere: NSEvent.modifierFlags.contains(.option))
            }
            .help(Text("input.screenshot_help"))
            .disabled(!workspace.canTakeScreenshot)
        }
        if !workspace.device.isInstance {
            Button("input.full_page", symbol: "trail.full-page") {
                workspace.captureScreenshot(fullPage: true)
            }
            .help(Text("input.full_page_help"))
            .disabled(!workspace.canTakeScreenshot)
        }

    }
}

extension DeviceWorkspaceController {
    var isRecordingClip: Bool { captureLibrary?.isRecording(deviceID: device.id) == true }
    var canToggleClip: Bool { isRecordingClip || (device.supportsVideoCapture && captureLibrary?.isAvailable == true && acceptsInput) }

    func toggleClip() {
        guard canToggleClip, let captureLibrary else { return }
        Task {
            if let error = await captureLibrary.toggleRecording(deviceID: device.id) { presentedError = error }
        }
    }
}

struct DeviceRecordButton: View {
    let workspace: DeviceWorkspaceController
    @State private var recordModel = ClipRecordToolbarModel()

    var body: some View {
        ClipRecordToolbarControl(model: recordModel, measuring: true)
            .onChange(of: RecordingStatus(
                deviceID: workspace.device.id,
                recording: workspace.isRecordingClip,
                startedAt: workspace.captureLibrary?.recordingStartedAt(deviceID: workspace.device.id),
                enabled: workspace.canToggleClip
            ), initial: true) { _, status in
                recordModel.isEnabled = status.enabled
                if let startedAt = status.startedAt { recordModel.startedAt = startedAt }
                recordModel.recording = status.recording
                recordModel.toggle = workspace.toggleClip
            }
    }

    private struct RecordingStatus: Equatable {
        let deviceID: String
        let recording: Bool
        let startedAt: Date?
        let enabled: Bool
    }
}
