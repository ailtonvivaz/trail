import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceDetailView: View {
    @Bindable var workspace: DeviceWorkspaceController
    let state: DesktopAppState
    /// Shown in the device's own window (`DetachedDeviceWindows`).
    var detached = false

    var body: some View {
        // One canvas instance for every state: the bars and the shell never rebuild, only the
        // screen content changes.
        DeviceCanvasView(workspace: workspace, detached: detached)
        .navigationTitle(workspace.device.name)
        .stopUsingConfirmation(state: state, origin: .canvas, deviceID: workspace.device.id)
        .confirmationDialog(
            "workspace.shutdown_confirmation.title",
            isPresented: stopDeviceConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button(
                "workspace.shutdown_device",
                role: .destructive,
                action: workspace.confirmDeviceStop
            )
            Button(
                "action.cancel",
                role: .cancel,
                action: workspace.cancelDeviceStopConfirmation
            )
        } message: {
            Text("workspace.shutdown_confirmation.message")
        }
        .confirmationDialog(
            "workspace.restart_confirmation.title",
            isPresented: restartDeviceConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button(
                "workspace.restart_confirmation.action",
                role: .destructive,
                action: workspace.restartDevice
            )
            Button(
                "action.cancel",
                role: .cancel,
                action: workspace.cancelDeviceRestartConfirmation
            )
        } message: {
            switch workspace.device.platform {
            case .android: Text("workspace.restart_confirmation.message.android")
            case .iOS: Text("workspace.restart_confirmation.message.ios")
            }
        }
        .fileExporter(
            isPresented: screenshotExporterPresented,
            document: workspace.screenshotExportRequest?.document,
            contentTypes: [.png],
            defaultFilename: workspace.screenshotExportRequest?.suggestedFilename,
            onCompletion: { result in
                switch result {
                case let .success(url):
                    workspace.screenshotExportSucceeded(at: url)
                case let .failure(error):
                    workspace.screenshotExportFailed(error)
                }
            },
            onCancellation: workspace.cancelScreenshotExport
        )
        .deviceEffectConfirmation(Binding(
            get: { workspace.applications.pendingConfirmation },
            set: { workspace.applications.pendingConfirmation = $0 }
        ))
        .errorAlert(error: presentedError.wrappedValue) { presentedError.wrappedValue = nil }
        .sheet(isPresented: Binding(
            get: { workspace.showsScreenReaderShortcuts },
            set: { workspace.showsScreenReaderShortcuts = $0 }
        )) {
            ScreenReaderShortcutsSheet(workspace: workspace)
        }
        .background { ScreenReaderQuickNavKeys(reader: workspace.screenReader) }
    }

    private var screenshotExporterPresented: Binding<Bool> {
        Binding(
            get: { workspace.screenshotExportRequest != nil },
            set: { isPresented in
                if !isPresented, workspace.screenshotExportRequest != nil {
                    workspace.cancelScreenshotExport()
                }
            }
        )
    }

    private var stopDeviceConfirmationPresented: Binding<Bool> {
        Binding(
            get: { workspace.stopDeviceConfirmationRequested },
            set: { isPresented in
                if !isPresented {
                    workspace.cancelDeviceStopConfirmation()
                }
            }
        )
    }

    private var restartDeviceConfirmationPresented: Binding<Bool> {
        Binding(
            get: { workspace.restartDeviceConfirmationRequested },
            set: { isPresented in
                if !isPresented {
                    workspace.cancelDeviceRestartConfirmation()
                }
            }
        )
    }

    private var presentedError: Binding<PresentationError?> {
        Binding(
            get: {
                workspace.applications.presentedError ?? workspace.presentedError
            },
            set: { value in
                guard value == nil else { return }
                if workspace.applications.presentedError != nil {
                    workspace.applications.presentedError = nil
                } else {
                    workspace.presentedError = nil
                }
            }
        )
    }
}
