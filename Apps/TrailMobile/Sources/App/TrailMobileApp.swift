import SwiftUI
import TrailLogging
import TrailMirror
import UIKit

@main
struct TrailRemoteApp: App {
    @UIApplicationDelegateAdaptor(TrailRemoteAppDelegate.self) private var appDelegate
    @State private var store: RemoteStore

    init() {
        // Trail's log lines reach the unified log before anything logs (the store connects at
        // once). Debug builds keep every level; release takes `notice` and up, as Trail Desktop.
        #if DEBUG
        let minimum = TrailLogLevel.debug
        #else
        let minimum = TrailLog.platformMinimumLevel
        #endif
        TrailLog.install([TrailLogDestination(TrailOSLogSink(), from: minimum)])
        _store = State(initialValue: RemoteStore())
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                    store.appEnteredBackground()
                }
                #if DEBUG
                #endif
        }
        // iPad: a device in its own window, as Trail Desktop's "Open in Separate Window".
        WindowGroup(id: DetachedDeviceWindow.sceneID, for: RemoteDevice.ID.self) { $deviceID in
            if let deviceID {
                DetachedDeviceWindow(deviceID: deviceID)
                    .environment(store)
                    .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                        store.appEnteredBackground()
                    }
                    #if DEBUG
                    #endif
            }
        }
        // Opens as a window, not full screen, where the person uses windowed apps (iPadOS 26
        // Windowed Apps or Stage Manager); in Full Screen Apps the system opens it full.
        .defaultSize(width: 480, height: 820)
    }
}
