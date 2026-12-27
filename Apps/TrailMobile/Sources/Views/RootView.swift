import SwiftUI
import TrailMirror

/// The Macs' devices beside the selected device's mirror (a sidebar on iPad, a stack on iPhone),
/// with pairing in a sheet over them: the first Mac and any other alike.
struct RootView: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            #if DEBUG
            if let spike = UserDefaults.standard.string(forKey: "TrailMobileSpikeMTLS") {
                NavigationStack { MTLSSpikeView(configuration: spike) }
            } else {
                content
            }
            #else
            content
            #endif
        }
        .background { SceneFullScreenReader { store.sceneIsFullScreen = $0 } }
        #if DEBUG
        .debugFloatingButtonWindow(store: store)
        #endif
        .modifier(FullScreenHost())
        .sheet(isPresented: showsSettings) {
            SettingsView()
        }
        .sheet(isPresented: Binding(get: { store.showsPairingSheet }, set: { store.showsPairingSheet = $0 })) {
            NavigationStack { PairingView() }
        }
        .stopUsingConfirmation()
        // A device this iPhone asked for is ready (the boot takes a while); something asked failed.
        .mobileHaptic(trigger: store.deviceReadyCount) { _, _ in MobileFeedback.success }
        .mobileHaptic(trigger: store.lastError) { _, new in new == nil ? nil : MobileFeedback.failure }
        // The system Camera opens the Mac's pairing QR here too.
        .onOpenURL { store.open($0) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { store.appBecameActive() }
        }
        .alert(
            "error.title",
            isPresented: Binding(get: { store.lastError != nil }, set: { if !$0 { store.lastError = nil } }),
            presenting: store.lastError
        ) { _ in
            Button("action.ok") { store.lastError = nil }
        } message: { message in
            Text(verbatim: message)
        }
    }

    private var showsSettings: Binding<Bool> {
        Binding(get: { store.showsSettings }, set: { store.showsSettings = $0 })
    }

    @ViewBuilder
    private var content: some View {
        Group {
            if !store.hostsLoaded {
                // The saved Macs are read at launch: the pairing screen must not flash before.
                Color(.systemBackground)
            } else {
                NavigationSplitView {
                    DeviceListView(showsSettings: showsSettings)
                        .hidesStatusBarInFullScreen()
                } detail: {
                    if store.hosts.isEmpty {
                        NoMacView()
                    } else if let device = store.selectedDevice, store.detachedDeviceIDs.contains(device.id) {
                        DetachedDeviceNotice(device: device)
                    } else if let device = store.selectedDevice {
                        MirrorView(device: device)
                            .id(device.id)
                    } else if store.isConnectingToHosts {
                        ProgressView("host.status.connecting")
                    } else if store.allHostsDown {
                        ContentUnavailableView {
                            Label("mac.unreachable", symbol: "trail.wifi-off")
                        } description: {
                            Text("host.notice.all_down")
                        } actions: {
                            Button("action.retry") { store.hosts.forEach(store.reconnect) }
                                .buttonStyle(.glassProminent)
                        }
                    } else {
                        ContentUnavailableView("device.empty_selection", symbol: "trail.iphone")
                    }
                }
                .hidesStatusBarInFullScreen()
            }
        }
    }
}

