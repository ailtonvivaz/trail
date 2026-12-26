import SwiftUI
import TrailMirror
import UIKit

/// One device's mirror in its own window (iPad). Closing the window, or "Back to Main
/// Window", brings the device back to the main window's detail.
struct DetachedDeviceWindow: View {
    static let sceneID = "device"

    @Environment(MobileStore.self) private var store
    let deviceID: RemoteDevice.ID

    var body: some View {
        NavigationStack {
            Group {
                if let device = store.device(deviceID) {
                    MirrorView(device: device)
                } else {
                    ContentUnavailableView("device.empty_selection", symbol: "trail.iphone")
                }
            }
            .hidesStatusBarInFullScreen()
        }
        .modifier(FullScreenHost())
        .onAppear { store.detachedDeviceIDs.insert(deviceID) }
        .onDisappear { store.detachedDeviceIDs.remove(deviceID) }
    }
}

/// "Open in Separate Window", where this iPhone or iPad shows several windows (iPad). Same
/// symbols as Trail Desktop: `pip.enter` to detach, `pip.exit` to bring back, `pip` detached.
struct DetachDeviceButton: View {
    @Environment(\.openWindow) private var openWindow
    let device: RemoteDevice

    var body: some View {
        if UIApplication.shared.supportsMultipleScenes {
            Button("window.detach", symbol: "trail.detach-window") {
                openWindow(id: DetachedDeviceWindow.sceneID, value: device.id)
            }
        }
    }
}

/// "Back to Main Window", in a device's own window: selects it there and closes this one.
struct AttachDeviceButton: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismissWindow) private var dismissWindow
    let device: RemoteDevice

    var body: some View {
        Button("window.attach", symbol: "trail.attach-window") {
            store.selectedDeviceID = device.id
            dismissWindow()
        }
    }
}

/// What the main window shows for a device that is in its own window.
struct DetachedDeviceNotice: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    let device: RemoteDevice

    var body: some View {
        // As Trail Desktop: the system's notice and no shell (an empty shell reads as a device
        // that is off); the device is live in one window only.
        ContentUnavailableView {
            Label("window.detached_title \(device.name)", symbol: "trail.detached-window")
        } description: {
            Text("window.detached_description")
        } actions: {
            Button("window.show_detached") {
                openWindow(id: DetachedDeviceWindow.sceneID, value: device.id)
            }
            Button("window.attach_here") {
                dismissWindow(id: DetachedDeviceWindow.sceneID, value: device.id)
            }
        }
        .navigationTitle(Text(verbatim: device.name))
        .navigationBarTitleDisplayMode(.inline)
    }
}
