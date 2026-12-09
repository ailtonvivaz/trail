import SwiftUI

extension View {
    /// The confirmation before Forget erases what Trail recorded of a physical device. Forget asks
    /// from the sidebar's menu and from the inspector's Info, each a view of its own, so the dialog
    /// belongs to the surface that asked (`DeviceForgetRequest.origin`).
    func forgetDeviceConfirmation(
        state: DesktopAppState,
        origin: DeviceForgetRequest.Origin
    ) -> some View {
        confirmationDialog(
            "device.forget.title",
            isPresented: Binding(
                get: { state.forgetRequest?.origin == origin },
                set: { if !$0 { state.cancelForgetDevice() } }
            ),
            titleVisibility: .visible,
            // The request as presented: the dismissal that follows a button may clear the state
            // before the action runs.
            presenting: state.forgetRequest.flatMap { $0.origin == origin ? $0 : nil }
        ) { request in
            Button("device.forget.confirm", role: .destructive) { state.confirmForgetDevice(request) }
            Button("action.cancel", role: .cancel) { state.cancelForgetDevice() }
        } message: { _ in
            Text("device.forget.message")
        }
    }
}
