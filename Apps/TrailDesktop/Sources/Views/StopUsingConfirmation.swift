import SwiftUI

extension View {
    /// The confirmation before Stop Using interrupts an agent or the CLI that also uses the device.
    /// Stop Using asks from the sidebar's menu, the inspector's Info and the canvas (its menu and
    /// card), each a view of its own, so the dialog belongs to the surface that asked
    /// (`DeviceStopUsingRequest.origin`); `deviceID` keeps two canvases of different devices apart.
    func stopUsingConfirmation(
        state: DesktopAppState,
        origin: DeviceStopUsingRequest.Origin,
        deviceID: String? = nil
    ) -> some View {
        let presented = state.stopUsingRequest.flatMap { request in
            request.origin == origin && (deviceID == nil || request.deviceID == deviceID) ? request : nil
        }
        return confirmationDialog(
            "device.stop_using.title",
            isPresented: Binding(
                get: { presented != nil },
                set: { if !$0 { state.cancelStopUsing() } }
            ),
            titleVisibility: .visible,
            // The request as presented: the dismissal that follows a button may clear the state
            // before the action runs.
            presenting: presented
        ) { request in
            Button("device.stop_using.confirm", role: .destructive) { state.confirmStopUsing(request) }
            Button("action.cancel", role: .cancel) { state.cancelStopUsing() }
        } message: { _ in
            Text("device.stop_using.message")
        }
    }
}
