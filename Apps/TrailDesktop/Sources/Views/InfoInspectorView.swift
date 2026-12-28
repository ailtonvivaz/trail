import SwiftUI
import TrailAppUI
import TrailMirror

/// Info: the device itself, read-mostly like Xcode's File inspector. What belongs to an app lives in
/// its detail in the Apps tab.
struct InfoInspectorView: View {
    let device: DesktopDevice
    /// Only orders the system services by what the selected app most likely uses.
    let selectedApplicationID: String?
    let selectedApplicationName: String?
    var instanceName: String?
    var instanceVersion: String?
    var instanceIcon: DesktopApplicationIcon?
    var instanceInspector: ReactNativeController?
    let services: SimulatorServicesController
    let regional: RegionalSettingsController
    /// Hides what the device reports it has no channel for.
    let toolAvailability: ToolAvailabilityController
    /// "Girar automaticamente" of a physical device; shown once read.
    let rotationLock: RotationLockController
    /// The device's sound on this Mac; nil on a physical device and while it is off.
    let sound: SoundOutputController?
    let installSoundDriver: () -> Void
    let pairing: DevicePairingController
    /// The region, rotation and system services sections need the device's Session: they show
    /// (and follow the daemon) only with a ready workspace. The device section is always there.
    let showsVolatile: Bool
    /// Asks to forget the device; nil when it cannot be forgotten.
    let forget: (() -> Void)?
    /// Asks to stop using the physical device; nil when it is not in use.
    let stopUsing: (() -> Void)?
    /// Follows the daemon's regional changes until the inspector closes.
    let keepRegionalCurrent: @MainActor () async -> Void
    /// The selected app's launch arguments, for when a change reopens it.
    let relaunchArguments: () -> [String]
    @State private var path: [SystemServicesRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            form
                .navigationDestination(for: SystemServicesRoute.self) { _ in
                    SystemServicesDetail(
                        controller: services,
                        applicationName: selectedApplicationName,
                        path: $path
                    )
                }
        }
        // Only the iOS Simulator has system services Trail can turn off.
        .task(id: ServicesTarget(
            platform: device.platform,
            applicationID: selectedApplicationID,
            showsVolatile: showsVolatile
        )) {
            guard showsVolatile, device.platform == .iOS, !device.isInstance else { return }
            // The CLI, an agent or another window may change them: the inspector follows while open,
            // and the first reading is what opens it.
            await services.follow(applicationID: selectedApplicationID)
        }
        .task(id: VolatileTarget(deviceID: device.id, showsVolatile: showsRegional)) {
            guard showsRegional else { return }
            // The topic's first reading is the device's state: no read before it.
            await keepRegionalCurrent()
        }
        .errorAlert(error: regional.presentedError) { regional.presentedError = nil }
    }

    private struct ServicesTarget: Hashable {
        let platform: DesktopDevicePlatform
        let applicationID: String?
        let showsVolatile: Bool
    }

    private struct VolatileTarget: Hashable {
        let deviceID: String
        let showsVolatile: Bool
    }

    private var showsRegional: Bool { showsVolatile && !toolAvailability.isUnsupported("regional") }

    private var form: some View {
        Form {
            Section(device.isInstance ? LocalizedStringResource("instance.inspector.title") : "info.device") {
                if let instanceName {
                    HStack(spacing: 9) {
                        if let instanceIcon { ApplicationIcon(icon: instanceIcon, size: 30) }
                        VStack(alignment: .leading) {
                            Text(verbatim: instanceName).font(.headline).lineLimit(1).truncationMode(.middle)
                            Text(device.platform == .android ? LocalizedStringResource("device.filter.android") : "device.filter.ios")
                                .foregroundStyle(.secondary).font(.callout)
                        }
                    }
                }
                identifierRow
                LabeledContent("info.state") {
                    // The whole state reads, right-aligned; Stop is an icon beside it
                    // (a text button cut the state to "Desconec…").
                    HStack(spacing: 6) {
                        Label(device.displayState.localizationKey, systemImage: "circle.fill")
                            .foregroundStyle(stateColor)
                            .labelStyle(InfoStatusLabelStyle())
                            .fixedSize()
                        if let stopUsing {
                            Button(action: stopUsing) {
                                Image(symbol: "trail.stop")
                            }
                            .buttonStyle(.borderless)
                            .help(Text("surface.usage.stop"))
                            .accessibilityLabel(Text("surface.usage.stop"))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
                if device.isPhysical {
                    connectionRow
                }
                if device.displayState == .disconnected, let lastSeen = device.lastSeen {
                    LabeledContent("info.last_seen") {
                        Text(lastSeen, format: .dateTime.day().month(.abbreviated).year().hour().minute())
                    }
                }
                if let model = device.model {
                    LabeledContent("info.model", value: model)
                }
                if let instance = device.appInstance {
                    if let instanceVersion {
                        LabeledContent("apps.version", value: instanceVersion)
                    }
                    LabeledContent("instance.engine", value: "\(instance.engine) \(instance.version)")
                    if let port = instance.loopbackPort {
                        LabeledContent("instance.port") {
                            Text(verbatim: String(port)).monospacedDigit().textSelection(.enabled)
                        }
                    }
                } else if let version = device.runtimeVersion {
                    LabeledContent("info.system", value: "\(device.platform == .iOS ? "iOS" : "Android") \(version)")
                }
            }

            if showsVolatile, let inspector = instanceInspector, inspector.isReactNativeApp, let status = inspector.status {
                ApplicationReactNativeSection(status: status) { await inspector.reconnect() }
            }

            if showsVolatile, let sound {
                SoundSection(sound: sound, needsDriver: installSoundDriver)
            }

            if showsVolatile, let automatic = rotationLock.automatic {
                Section {
                    Toggle("rotation_lock.auto_rotate", isOn: Binding(
                        get: { automatic },
                        set: { rotationLock.setAutomatic($0) }
                    ))
                } footer: {
                    if rotationLock.state?.changedByTrail == true {
                        Text("rotation_lock.changed_by_trail_footer")
                    }
                }
            }

            if showsRegional {
                RegionalSections(
                    controller: regional,
                    applicationName: selectedApplicationName,
                    relaunchArguments: relaunchArguments
                )
            }

            if showsVolatile, device.platform == .iOS, !device.isPhysical, !device.isInstance, services.catalog != nil {
                SystemServicesSection(controller: services)
            }

            if let forget {
                Section {
                    Button(action: forget) {
                        Label("device.forget.action", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
                } footer: {
                    Text("device.forget.message")
                }
            }
        }
        .formStyle(.grouped)
    }

    /// The platform's identifier (UDID on iOS, serial on Android), prominent, and the Trail reference
    /// (what `--device` takes), secondary; each copies in one click.
    private var identifierRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let instance = device.appInstance {
                copyableRow(label: "instance.app", value: instance.applicationID, copyHelp: "instance.copy_app_id", prominent: true)
            } else {
                copyableRow(
                    label: device.platform == .android ? LocalizedStringResource("info.serial") : LocalizedStringResource("info.udid"),
                    value: device.nativeIdentifier,
                    copyHelp: device.platform == .android ? LocalizedStringResource("device.copy_serial") : LocalizedStringResource("device.copy_udid"),
                    prominent: true
                )
            }
            copyableRow(
                label: "info.trail_reference",
                value: device.reference,
                copyHelp: "info.copy_reference",
                prominent: false
            )
        }
    }

    /// One line always: `LabeledContent` drops its value to a second line when it does not fit, so the
    /// row lays out the label and the value itself and the value truncates in the middle, with the
    /// copy button beside it.
    private func copyableRow(
        label: LocalizedStringResource,
        value: String,
        copyHelp: LocalizedStringResource,
        prominent: Bool
    ) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .fixedSize()
                .foregroundStyle(prominent ? .primary : .secondary)
            Spacer(minLength: 8)
            Text(verbatim: value)
                .monospaced()
                .font(prominent ? .callout : .caption)
                .foregroundStyle(prominent ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Button(copyHelp, systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(copyHelp)
        }
    }

    /// A physical device shows its routes while the Mac reaches it, otherwise none and the last one.
    @ViewBuilder
    private var connectionRow: some View {
        if device.presence == .disconnected {
            LabeledContent("wifi.connection.title") {
                if let route = device.lastTransport {
                    Text("info.connection.none \(route == .usb ? "USB" : "Wi-Fi")")
                } else {
                    Text("info.connection.none_plain")
                }
            }
        } else {
            PhysicalConnectionRow(device: device, pairing: pairing)
                .id(device.id)
        }
    }

    private var stateColor: Color {
        switch device.displayState {
        case .on, .connected, .inUse: .green
        case .starting, .stopping, .inUseByOtherTrail, .needsAttention, .opening, .reconnecting, .failed: .orange
        case .off, .disconnected: .secondary
        }
    }
}

/// Small status dot + text, the way System Settings shows a state.
struct InfoStatusLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon.font(.system(size: 6))
            configuration.title.foregroundStyle(.primary)
        }
    }
}

/// The routes of a physical device (cable, Wi-Fi) and which one the Session uses now.
private struct PhysicalConnectionRow: View {
    let device: DesktopDevice
    let pairing: DevicePairingController
    @State private var showsDetails = false

    var body: some View {
        LabeledContent("wifi.connection.title") {
            HStack(spacing: 10) {
                if device.transports.contains(.usb) {
                    routeIcon("trail.usb", active: device.activeTransport == .usb,
                              activeTitle: "wifi.connection.usb_in_use", availableTitle: "wifi.connection.usb_available")
                }
                if device.transports.contains(.network) {
                    routeIcon("trail.wifi", active: device.activeTransport == .network,
                              activeTitle: "wifi.connection.wifi_in_use", availableTitle: "wifi.connection.wifi_available")
                }
                if device.platform == .android, pairing.isADBLocalNetworkBlocked {
                    infoButton
                }
            }
        }
        .accessibilityElement(children: .contain)
        .onChange(of: pairing.isADBLocalNetworkBlocked) { showsDetails = false }
    }

    private func routeIcon(
        _ symbol: String,
        active: Bool,
        activeTitle: LocalizedStringResource,
        availableTitle: LocalizedStringResource
    ) -> some View {
        let title = active ? activeTitle : availableTitle
        return Image(symbol: symbol)
            .foregroundStyle(active ? .primary : .secondary)
            .fontWeight(active ? .semibold : .regular)
            .help(Text(title))
            .accessibilityRepresentation { Text(title) }
    }

    private var infoButton: some View {
        Button("wifi.connection.local_network_blocked", symbol: "trail.info") {
            showsDetails = true
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help("wifi.connection.local_network_blocked")
        .popover(isPresented: $showsDetails, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 10) {
                Text("wifi.connection.local_network_access")
                    .font(.headline)
                if pairing.isADBServerRestartOffered {
                    adbServerDetails
                } else {
                    Text("wifi.diagnostic.adb_local_network_denied")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("wifi.connection.open_settings") { pairing.openLocalNetworkSettings() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(width: 232, alignment: .leading)
            .padding(14)
        }
    }

    /// The adb server of another program: the click on "Restart adb" is the person's consent, the
    /// warning sits right above it (no alert).
    @ViewBuilder private var adbServerDetails: some View {
        Text("wifi.connection.adb_other_program")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        Text("wifi.connection.adb_restart_warning")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if pairing.adbRestart == .failed {
            Label("wifi.connection.restart_adb_failed", symbol: "trail.warning-fill")
                .font(.callout)
                .symbolRenderingMode(.multicolor)
                .fixedSize(horizontal: false, vertical: true)
        }
        if pairing.adbRestart == .restarting {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("wifi.connection.restarting_adb")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        } else {
            Button("wifi.connection.restart_adb") { pairing.restartADBServer() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
    }
}
