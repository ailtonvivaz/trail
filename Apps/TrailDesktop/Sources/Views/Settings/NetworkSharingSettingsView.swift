import AppKit
import SwiftUI
import TrailClient

/// Settings › Network: physical devices on the same Wi-Fi open the domains here through this Mac's network and
/// VPN. Off by default.
struct NetworkSharingSettingsView: View {
    @Bindable var controller: NetworkSharingController

    @State private var newDomain = ""
    @State private var showsAddDevice = false
    @State private var removing: TrailNetworkSharingDevice?
    @FocusState private var isDomainFocused: Bool

    var body: some View {
        SettingsPage {
            if let status = controller.status {
                sharingSection(status)
                domainsSection(status)
                if status.enabled { devicesSection(status) }
            } else {
                Section { ProgressView().controlSize(.small).frame(maxWidth: .infinity) }
            }
        }
        .sheet(isPresented: $showsAddDevice) { NetworkSharingAddDeviceSheet(controller: controller) }
        .onChange(of: controller.status?.listening) { _, listening in
            if listening != true { showsAddDevice = false }
        }
        .confirmationDialog(
            Text("network_sharing.remove_title \(removing?.displayName ?? "")"),
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { device in
            Button("network_sharing.remove", role: .destructive) {
                Task { await controller.removeDevice(device) }
            }
        } message: { _ in
            Text("network_sharing.remove_message")
        }
        .alert(item: $controller.presentedError) { error in
            Alert(
                title: Text("error.title"),
                message: Text(error.localizationKey),
                dismissButton: .default(Text("action.ok"))
            )
        }
    }

    private func sharingSection(_ status: TrailNetworkSharingStatus) -> some View {
        Section {
            // No switch until there is something to share: the row says what to add, with the field ready.
            if status.domains.isEmpty {
                SettingsRow(title: "network_sharing.enabled", subtitle: "network_sharing.needs_domain") {
                    Image(systemName: "network").foregroundStyle(.secondary)
                } trailing: {
                    EmptyView()
                }
                .onAppear { isDomainFocused = true }
            } else {
                Toggle(isOn: Binding(
                    get: { controller.isEnabled },
                    set: { enabled in Task { await controller.setEnabled(enabled) } }
                )) {
                    Text("network_sharing.enabled")
                    Text("network_sharing.enabled_help")
                }
                .disabled(!controller.canChange)
            }

            if status.enabled {
                if !status.devices.isEmpty, status.devices.allSatisfy(\.addressChanged) {
                    SettingsRow(
                        title: "network_sharing.address_changed.title", subtitle: "network_sharing.address_changed.help"
                    ) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    } trailing: {
                        EmptyView()
                    }
                } else {
                    statusRow(status)
                }
            }
        }
    }

    @ViewBuilder
    private func statusRow(_ status: TrailNetworkSharingStatus) -> some View {
        switch status.issue {
        case .noLocalNetwork:
            Label("network_sharing.no_local_network", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case .portUnavailable:
            Label("network_sharing.port_unavailable \(String(status.port))", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        case nil:
            let inUse = status.devices.count { $0.inUse }
            HStack(spacing: 8) {
                Circle().fill(.green).frame(width: 7, height: 7).accessibilityHidden(true)
                Text("remote.active_local_network")
                Spacer()
                if inUse > 0 { Text("network_sharing.in_use_count \(inUse)") }
            }
            .foregroundStyle(.secondary)
        }
    }

    private func domainsSection(_ status: TrailNetworkSharingStatus) -> some View {
        Section {
            ForEach(status.domains, id: \.self) { domain in
                SettingsRow(verbatimTitle: domain) {
                    Image(systemName: "globe").foregroundStyle(.secondary)
                } trailing: {
                    Button {
                        Task { await controller.removeDomain(domain) }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(Text("network_sharing.remove"))
                    .accessibilityLabel(Text("network_sharing.remove_domain \(domain)"))
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    TextField("network_sharing.new_domain", text: $newDomain, prompt: Text(verbatim: "example.com"))
                        .labelsHidden()
                        .autocorrectionDisabled()
                        .focused($isDomainFocused)
                        .onSubmit(addDomain)
                        .onChange(of: newDomain) { controller.clearInvalidDomain() }
                    Button("network_sharing.add", action: addDomain)
                        .disabled(newDomain.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if controller.isInvalidDomain {
                    Text("network_sharing.invalid_domain").font(.callout).foregroundStyle(.orange)
                }
            }
        } header: {
            Text("network_sharing.domains")
        } footer: {
            Text("network_sharing.domains_footer")
        }
    }

    private func devicesSection(_ status: TrailNetworkSharingStatus) -> some View {
        Section {
            if status.devices.isEmpty {
                SettingsRow(title: "network_sharing.no_devices.title", subtitle: "network_sharing.no_devices.help") {
                    Image(systemName: "iphone.and.arrow.forward").foregroundStyle(.secondary)
                } trailing: {
                    Button("network_sharing.add_device") { showsAddDevice = true }.disabled(!status.listening)
                }
            } else {
                ForEach(status.devices) { device in
                    // "Used 5 minutes ago" moves on with nothing new from the daemon.
                    TimelineView(.everyMinute) { _ in deviceRow(device) }
                }
            }
        } header: {
            let canAdd = !status.devices.isEmpty && status.listening
            SettingsSectionHeader(
                actionTitle: canAdd ? "network_sharing.add_device" : nil,
                action: canAdd ? { showsAddDevice = true } : nil
            ) {
                Text("network_sharing.devices")
            }
        } footer: {
            if !status.devices.isEmpty { Text("network_sharing.devices_footer") }
        }
    }

    private func deviceRow(_ device: TrailNetworkSharingDevice) -> some View {
        let detail = [device.ipAddress, String(localized: device.useText)].compactMap(\.self).joined(separator: " · ")
        return SettingsRow(verbatimTitle: device.displayName, verbatimSubtitle: detail) {
            Image(systemName: device.systemImage).foregroundStyle(.secondary)
        } trailing: {
            Menu {
                Button("network_sharing.remove", role: .destructive) {
                    // One whose Wi-Fi never had the address has nothing to undo.
                    if device.lastUsedAt == nil {
                        Task { await controller.removeDevice(device) }
                    } else {
                        removing = device
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(Text("remote.client_actions"))
        }
    }

    private func addDomain() {
        let domain = newDomain
        guard !domain.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        Task {
            if await controller.addDomain(domain), newDomain == domain { newDomain = "" }
        }
    }
}

extension TrailNetworkSharingDevice {
    var displayName: String {
        if let name { return name }
        return switch kind {
        case .iphone: "iPhone"
        case .ipad: "iPad"
        case .android: "Android"
        case .other: String(localized: "network_sharing.device.unnamed")
        }
    }

    var systemImage: String {
        switch kind {
        case .iphone: "iphone"
        case .ipad: "ipad"
        case .android, .other: "smartphone"
        }
    }

    var useText: LocalizedStringResource {
        if addressChanged { return "network_sharing.device.add_again" }
        if inUse { return "network_sharing.device.in_use" }
        guard let lastUsedAt else { return "network_sharing.device.not_set_up" }
        return "network_sharing.device.last_used \(lastUsedAt.formatted(.relative(presentation: .named)))"
    }
}

/// The QR code a device scans with its camera. It opens a page this Mac serves, with the steps.
private struct NetworkSharingAddDeviceSheet: View {
    let controller: NetworkSharingController

    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    /// When each device last read a code.
    private var scans: [String: Date] {
        Dictionary(uniqueKeysWithValues: (controller.status?.devices ?? []).map { ($0.id, $0.addedAt) })
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("network_sharing.sheet.title")
                .font(.headline)
            Text("network_sharing.sheet.help")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if let invitation = controller.invitation, let image = PairingQRCode.image(invitation.url) {
                Image(decorative: image, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 176, height: 176)
                    .padding(10)
                    .background(.white, in: .rect(cornerRadius: 10))
                    .accessibilityLabel(Text("network_sharing.sheet.qr_label"))
            } else {
                RoundedRectangle(cornerRadius: 10)
                    .fill(.quaternary.opacity(0.4))
                    .frame(width: 196, height: 196)
                    .overlay { ProgressView().controlSize(.small) }
            }

            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = controller.renewsAt.map { max(0, Int($0.timeIntervalSince(context.date).rounded(.up))) }
                Text("network_sharing.sheet.new_code \(left ?? Int(NetworkSharingController.invitationInterval))")
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    guard let url = controller.invitation?.url else { return }
                    RemoteAccessSettingsView.copyConcealed(url)
                    copied = true
                } label: {
                    // Fixed icon box: the two symbols differ in height, which would make the sheet jump.
                    HStack(spacing: 6) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 14, height: 14)
                        Text(copied ? LocalizedStringResource("remote.link_copied") : "remote.copy_link")
                    }
                }
                .disabled(controller.invitation == nil)
                .help(Text("network_sharing.sheet.copy_link_help"))
                Spacer()
                Button("action.close") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
        // Whoever scans it is added: keep it out of screen capture and sharing while it shows.
        .hiddenFromScreenSharing()
        .task { await controller.renewInvitations() }
        // A device read the code, new or already in the list: the other steps are on it, and its row shows how
        // they go.
        .onChange(of: scans) { before, after in
            if after.contains(where: { before[$0.key] != $0.value }) { dismiss() }
        }
        .task(id: copied) {
            guard copied else { return }
            do {
                try await Task.sleep(for: .seconds(2))
                copied = false
            } catch {
                return // The sheet closed, or the link was copied again.
            }
        }
        .onChange(of: controller.presentedError) { _, error in
            if error != nil { dismiss() }
        }
        .onDisappear { controller.endInvitations() }
    }
}
