import SwiftUI

extension View {
    /// The confirmation before Delete removes a simulator or emulator from the Mac. The sidebar's
    /// menu and the Device menu ask. A device that is on says Trail shuts it down first.
    func deleteDeviceConfirmation(state: DesktopAppState) -> some View {
        confirmationDialog(
            "device.delete.title",
            isPresented: Binding(
                get: { state.deleteRequest != nil },
                set: { if !$0 { state.cancelDeleteDevice() } }
            ),
            titleVisibility: .visible,
            // The request as presented: the dismissal that follows a button may clear the state
            // before the action runs.
            presenting: state.deleteRequest
        ) { request in
            Button("device.delete.confirm", role: .destructive) { state.confirmDeleteDevice(request) }
            Button("action.cancel", role: .cancel) { state.cancelDeleteDevice() }
        } message: { request in
            if request.isOn {
                Text("device.delete.message_on")
            } else {
                Text("device.delete.message")
            }
        }
    }
}
