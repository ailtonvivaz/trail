import AppKit
import SwiftUI
import TrailMirror

/// Settings › Platforms: clean per-platform readiness from `HostReadinessReport` (`trail doctor`),
/// global iOS Simulator slim-boot default (`DaemonSimulatorProfileStore`) and actionable advisories.
/// Readiness arrives by push (`hostReadiness` topic): the pane has no footer, no Check Again.
struct PlatformsSettingsPane: View {
    let state: DesktopAppState
    let settings: DesktopSettingsController

    @State private var showFrameAdvisories = false

    private var readiness: DesktopHostReadiness? {
        state.operability.snapshot?.hostReadiness
    }

    private var isProbing: Bool {
        if case .probing = state.operability.phase { return true }
        return false
    }

    // The simulator/emulator probe; physical adapters only feed the device attention rows.
    private var iosProbe: DesktopHostReadinessProbe? {
        readiness?.probes.first { $0.platform == .iOS && !$0.isPhysical }
    }

    private var androidProbe: DesktopHostReadinessProbe? {
        readiness?.probes.first { $0.platform == .android && !$0.isPhysical }
    }

    var body: some View {
        SettingsPage {
            if let iosProbe {
                platformSection(iosProbe, isIOS: true)
            }
            if let androidProbe {
                platformSection(androidProbe, isIOS: false)
            }
            if iosProbe != nil || androidProbe != nil {
                Section("settings.platforms.physical_devices") {
                    wirelessOnPlugRows
                }
            }
            if iosProbe == nil && androidProbe == nil {
                Section {
                    SettingsRow(
                        title: isProbing
                            ? "settings.platforms.checking"
                            : "settings.platforms.unavailable_title",
                        subtitle: isProbing
                            ? nil
                            : "settings.platforms.unavailable_subtitle"
                    ) {
                        if isProbing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(symbol: "trail.warning-fill")
                                .foregroundStyle(.orange)
                        }
                    } trailing: {
                        EmptyView()
                    }
                }
            }
        }
        .devicePreparationAlert(state.pairing)
    }

    /// The setup entry says Xcode itself is the problem (missing, too old, first launch).
    private var isXcodeProblem: Bool {
        let controller = state.platformSetup
        return controller.entry(for: .ios).flatMap {
            PlatformSetupRowContent.make(entry: $0, progress: controller.progress(for: .ios))
        }?.isXcodeProblem ?? false
    }

    /// Physical devices of a platform that need attention (healthy ones stay out of Settings).
    private func attentionDevices(on platform: DesktopDevicePlatform) -> [DesktopPhysicalDeviceReadiness] {
        (readiness?.probes ?? [])
            .filter { $0.platform == platform }
            .flatMap(\.physicalDevices)
            .filter { !$0.ok }
    }

    /// Status icon + toolchain title and path, with the substituted-Xcode caption and ⓘ.
    private func summaryRow(_ probe: DesktopHostReadinessProbe, isIOS: Bool) -> some View {
        let substitutedVersion: String? = isIOS && probe.toolchain?.selection == "matched_simulator"
            ? probe.toolchain?.selectedVersion
            : nil
        return HStack(alignment: .center, spacing: 10) {
            Group {
                if substitutedVersion != nil {
                    Image(symbol: "trail.success-fill").foregroundStyle(.green)
                } else {
                    statusIcon(for: probe)
                }
            }
            .frame(width: 20, alignment: .center)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(summaryTitle(for: probe, isIOS: isIOS))
                    .fixedSize(horizontal: false, vertical: true)
                if let toolchain = probe.toolchain {
                    RevealablePathView(path: toolchain.path)
                }
                if let substitutedVersion, let toolchain = probe.toolchain {
                    HStack(spacing: 4) {
                        Text("settings.platforms.xcode_substituted \(substitutedVersion)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        XcodeSubstitutionInfoButton(
                            inUseVersion: toolchain.version,
                            command: Self.selectCommand(for: toolchain.path)
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if probe.status == .notConfigured {
                Text("settings.platforms.status.not_configured")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// `sudo xcode-select -s <Xcode.app>` for the in-use developer directory.
    private static func selectCommand(for developerPath: String) -> String {
        let suffix = "/Contents/Developer"
        let app = developerPath.hasSuffix(suffix) ? String(developerPath.dropLast(suffix.count)) : developerPath
        let needsQuotes = app.contains { !($0.isLetter || $0.isNumber || "/._-".contains($0)) }
        return "sudo xcode-select -s " + (needsQuotes ? "'\(app.replacingOccurrences(of: "'", with: "'\\''"))'" : app)
    }

    @ViewBuilder
    private func platformSection(_ probe: DesktopHostReadinessProbe, isIOS: Bool) -> some View {
        Section(isIOS ? "settings.platforms.ios" : "settings.platforms.android") {
            if isXcodeProblem && isIOS {
                // Xcode problems live on the Xcode row itself; the simulator row hides then.
                PlatformSetupRow(
                    controller: state.platformSetup,
                    platform: .ios,
                    title: "platform_setup.title.xcode"
                )
            } else {
                summaryRow(probe, isIOS: isIOS)
            }

            // What the platform needs to get a device, and the job that gets it there.
            if !(isIOS && isXcodeProblem) {
                PlatformSetupRow(
                    controller: state.platformSetup,
                    platform: isIOS ? .ios : .android,
                    title: nil
                )
            }

            if isIOS && probe.status != .notConfigured {
                PendingToggle(
                    isOn: settings.globalSimulatorSlimEnabled ?? false,
                    pending: settings.pendingSimulatorSlim,
                    set: { settings.setGlobalSimulatorSlim($0) }
                ) {
                    Text("settings.platforms.ios.slim")
                    Text("settings.platforms.ios.slim_subtitle")
                }
                .disabled(settings.globalSimulatorSlimEnabled == nil)

                if let error = settings.simulatorSlimError {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                MicrophoneDriverRow(controller: state.microphoneDriver)
            }

            InstanceEngineRow(controller: state.platformSetup, platform: isIOS ? .ios : .android)

            if let skew = probe.toolchain?.payloadSkew {
                SettingsCommandRow(
                    icon: "trail.warning-fill",
                    iconColor: .orange,
                    title: "settings.platforms.ios.payload_skew_title",
                    detail: "settings.platforms.ios.payload_skew_detail \(skew.installedVersion) \(probe.toolchain?.version ?? "")",
                    command: skew.repairCommand
                )
            }

            let repairableAdvisories = probe.shellFrameAdvisories.filter(\.canRepair)
            let unrepairableAdvisories = probe.shellFrameAdvisories.filter { !$0.canRepair }

            if repairableAdvisories.count == 1, let advisory = repairableAdvisories.first {
                let isRepairing = settings.repairingFrameDeviceIDs.contains(advisory.deviceID)
                SettingsRow(
                    verbatimTitle: deviceDisplayName(for: advisory),
                    subtitle: "settings.platforms.android.frame_advisory_subtitle"
                ) {
                    Image(symbol: "trail.info")
                        .foregroundStyle(.secondary)
                } trailing: {
                    if isRepairing {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("settings.platforms.android.repair_frame") {
                            settings.repairDeviceFrames([advisory.deviceID]) {}
                        }
                    }
                }
            } else if repairableAdvisories.count > 1 {
                let ids = repairableAdvisories.map(\.deviceID)
                let anyRepairing = ids.contains { settings.repairingFrameDeviceIDs.contains($0) }
                DisclosureGroup(isExpanded: $showFrameAdvisories) {
                    ForEach(repairableAdvisories) { advisory in
                        let isRepairing = settings.repairingFrameDeviceIDs.contains(advisory.deviceID)
                        let isRepaired = settings.repairedFrameDeviceIDs.contains(advisory.deviceID)
                        SettingsRow(
                            verbatimTitle: deviceDisplayName(for: advisory),
                            subtitle: nil
                        ) {
                            Image(symbol: "trail.android-phone")
                                .foregroundStyle(.secondary)
                        } trailing: {
                            if isRepaired {
                                Image(symbol: "trail.success-fill")
                                    .foregroundStyle(.green)
                                    .accessibilityLabel(Text("settings.platforms.android.repaired"))
                            } else if isRepairing {
                                ProgressView().controlSize(.small)
                            } else {
                                Button("settings.platforms.android.repair_frame") {
                                    settings.repairDeviceFrames([advisory.deviceID]) {}
                                }
                            }
                        }
                    }
                } label: {
                    SettingsRow(
                        title: "settings.platforms.android.frame_advisory_count \(repairableAdvisories.count)",
                        subtitle: "settings.platforms.android.frame_advisory_subtitle"
                    ) {
                        Image(symbol: "trail.info")
                            .foregroundStyle(.secondary)
                    } trailing: {
                        if anyRepairing {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("settings.platforms.android.repair_all_frames") {
                                settings.repairDeviceFrames(ids) {}
                            }
                        }
                    }
                }
            }

            ForEach(unrepairableAdvisories) { advisory in
                SettingsRow(
                    verbatimTitle: deviceDisplayName(for: advisory),
                    subtitle: "settings.platforms.android.frame_unavailable_subtitle"
                ) {
                    Image(symbol: "trail.info")
                        .foregroundStyle(.secondary)
                } trailing: {
                    EmptyView()
                }
            }

            if !isIOS, let error = settings.frameRepairError {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !isIOS, state.pairing.isADBLocalNetworkBlocked {
                ADBLocalNetworkAdvisoryRow(pairing: state.pairing)
            }

            ForEach(attentionDevices(on: probe.platform), id: \.deviceID) { device in
                PhysicalDeviceAttentionRow(
                    device: device,
                    pairing: state.pairing,
                    isAndroid: !isIOS,
                    transports: state.devices.first { $0.id == device.deviceID }?.transports ?? []
                )
            }

            if probe.status == .notConfigured, let reason = probe.setupReason {
                SettingsRow(
                    title: reason.localizedGuidance,
                    subtitle: nil
                ) {
                    Image(symbol: "trail.info")
                        .foregroundStyle(.secondary)
                } trailing: {
                    EmptyView()
                }
            } else if probe.isMissingDevicesOnly {
                SettingsRow(
                    title: isIOS
                        ? "settings.platforms.ios.no_devices"
                        : "settings.platforms.android.no_devices",
                    subtitle: isIOS
                        ? "settings.platforms.ios.no_devices_subtitle"
                        : "settings.platforms.android.no_devices_subtitle"
                ) {
                    Image(symbol: "trail.info")
                        .foregroundStyle(.secondary)
                } trailing: {
                    EmptyView()
                }
            } else if probe.status == .blocked || probe.status == .unavailable,
                      let localized = probe.localizedDiagnostic {
                SettingsRow(title: localized, subtitle: nil) {
                    Image(symbol: "trail.warning-fill")
                        .foregroundStyle(.orange)
                } trailing: {
                    EmptyView()
                }
            } else if probe.status == .blocked || probe.status == .unavailable,
                      let message = probe.diagnosticMessage, !message.isEmpty {
                // A code the Desktop has no text for yet: the daemon's own message, as the last resort.
                SettingsRow(
                    verbatimTitle: message
                ) {
                    Image(symbol: "trail.warning-fill")
                        .foregroundStyle(.orange)
                } trailing: {
                    EmptyView()
                }
            }
        }
    }

    /// Daemon setting `turnOnWirelessWhenPlugged`, off by default: the footer says what it does.
    @ViewBuilder
    private var wirelessOnPlugRows: some View {
        PendingToggle(
            isOn: settings.turnsOnWirelessWhenPlugged ?? false,
            pending: settings.pendingWirelessOnPlug,
            set: { settings.setWirelessOnPlug($0) }
        ) {
            Text("settings.platforms.wireless_on_plug")
            Text("settings.platforms.wireless_on_plug_subtitle")
        }
        .disabled(settings.turnsOnWirelessWhenPlugged == nil)

        if let error = settings.wirelessOnPlugError {
            Text(error)
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func statusIcon(for probe: DesktopHostReadinessProbe) -> some View {
        switch probe.status {
        case .ready:
            if probe.toolchain?.payloadSkew != nil {
                Image(symbol: "trail.warning-fill").foregroundStyle(.orange)
            } else {
                Image(symbol: "trail.success-fill").foregroundStyle(.green)
            }
        case .blocked:
            Image(symbol: "trail.warning-fill").foregroundStyle(.orange)
        case .unavailable:
            Image(symbol: "trail.error-fill").foregroundStyle(.red)
        case .notConfigured:
            Image(systemName: "minus.circle").foregroundStyle(.secondary)
        }
    }

    private func deviceDisplayName(for advisory: DesktopShellFrameAdvisory) -> String {
        state.devices.first { $0.id == advisory.deviceID }?.name
            ?? advisory.deviceID
    }

    private func summaryTitle(for probe: DesktopHostReadinessProbe, isIOS: Bool) -> LocalizedStringResource {
        if let toolchain = probe.toolchain {
            if !isIOS && toolchain.version == "detected" {
                return "settings.platforms.android.sdk_title"
            }
            let toolName = isIOS ? "Xcode" : "Android SDK"
            let versionLabel = toolchain.build.map { "\(toolchain.version) (\($0))" } ?? toolchain.version
            return "settings.platforms.toolchain_title \(toolName) \(versionLabel)"
        }
        switch probe.status {
        case .ready:
            return "settings.platforms.status.ready"
        case .notConfigured:
            return "settings.platforms.status.not_configured"
        case .blocked:
            return probe.isMissingDevicesOnly
                ? "settings.platforms.status.no_devices"
                : "settings.platforms.status.needs_attention"
        case .unavailable:
            return "settings.platforms.status.unavailable"
        }
    }
}
