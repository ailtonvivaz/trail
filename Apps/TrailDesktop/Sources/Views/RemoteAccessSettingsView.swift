import AppKit
import CoreImage
import SwiftUI
import TrailClient
import TrailMirror

/// Settings › Remote. Off by default; on, paired iPhones and iPads reach this Mac's
/// devices over the local network.
struct RemoteAccessSettingsView: View {
    @Bindable var controller: RemoteAccessController
    /// Brings the approval window forward (it lives outside Settings, so a notice can open it too).
    var reviewRequest: (String) -> Void = { _ in }

    @State private var showPairingSheet = false
    @State private var showNetworkDetails = false
    @State private var revoking: TrailRemoteClient?
    /// When the last copied pairing link stops working: its own window, not the QR's.
    @State private var copiedLinkExpiry: Date?
    /// The pasteboard's change count right after copying a pairing link: still equal at expiry
    /// means the link is still there, and it is cleared (kept on the parent so closing the sheet
    /// does not cancel the cleanup).
    @State private var copiedChangeCount: Int?

    var body: some View {
        SettingsPage {
            accessSection
            if let status = controller.status, status.enabled {
                if !status.pendingRequests.isEmpty {
                    requestsSection(status)
                }
                clientsSection(status)
            }
            iosAppSection
        }
        .disabled(controller.status == nil)
        .overlay {
            if controller.status == nil {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .task { if controller.status == nil { await controller.refresh() } }
        .task(id: copiedChangeCount) {
            guard let count = copiedChangeCount, let expiry = copiedLinkExpiry else { return }
            // The secret leaves the pasteboard when it stops working, unless something
            // else was copied since.
            try? await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            if NSPasteboard.general.changeCount == count {
                NSPasteboard.general.clearContents()
            }
        }
        .onDisappear { controller.closeQRPairing() }
        .onChange(of: controller.status?.enabled) { _, enabled in
            if enabled == false {
                showPairingSheet = false
                showNetworkDetails = false
            }
        }
        .sheet(isPresented: $showPairingSheet, onDismiss: { controller.closeQRPairing() }) {
            RemotePairingModalSheet(controller: controller) {
                await copyPairingLink()
            }
        }
        .confirmationDialog(
            Text("remote.revoke_title \(revoking?.deviceName ?? "")"),
            isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
            presenting: revoking
        ) { client in
            Button("remote.revoke", role: .destructive) {
                Task { await controller.revoke(client) }
            }
        } message: { _ in
            Text("remote.revoke_message")
        }
        .alert(item: $controller.presentedError) { error in
            Alert(
                title: Text("error.title"),
                message: Text(error.localizationKey),
                dismissButton: .default(Text("action.ok"))
            )
        }
    }

    private var accessSection: some View {
        let status = controller.status
        return Section {
            Toggle(isOn: Binding(
                get: { controller.pendingEnabled ?? status?.enabled ?? false },
                set: { enabled in Task { await controller.setEnabled(enabled) } }
            )) {
                Text("remote.enabled")
                if let status, !status.enabled, !status.clients.isEmpty {
                    Text("remote.disabled_clients_notice \(status.clients.count)")
                } else {
                    Text("remote.enabled_help")
                }
            }
            .disabled(status == nil || controller.isChanging)

            if controller.isTurningOn {
                SettingsRow(title: "remote.turning_on", subtitle: "remote.turning_on_detail") {
                    Image(symbol: "trail.network").foregroundStyle(.secondary)
                } trailing: {
                    ProgressView().controlSize(.small)
                }
            } else if let status, status.enabled {
                if controller.isLocalNetworkDenied {
                    RemoteLocalNetworkAdvisoryRow(controller: controller)
                } else {
                    HStack(spacing: 8) {
                        if status.listening {
                            Circle()
                                .fill(.green)
                                .frame(width: 7, height: 7)
                            Text("remote.active_local_network")
                                .foregroundStyle(.secondary)
                        } else {
                            Label("remote.not_listening", symbol: "trail.warning-fill")
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        Button {
                            showNetworkDetails.toggle()
                        } label: {
                            Image(symbol: "trail.info")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(Text("remote.network_details_help"))
                        .accessibilityLabel(Text("remote.network_details_help"))
                        .popover(isPresented: $showNetworkDetails, arrowEdge: .trailing) {
                            networkDetailsPopover(status)
                        }
                    }
                }

                if let until = status.nearbyPairing.pausedUntil, until > Date() {
                    SettingsRow(
                        title: "remote.nearby_paused",
                        subtitle: "remote.nearby_paused_help"
                    ) {
                        Image(symbol: "trail.pause")
                            .foregroundStyle(.orange)
                    } trailing: {
                        Button("remote.nearby_resume") {
                            Task { await controller.resumeNearbyPairing() }
                        }
                    }
                }
            }
        }
    }

    /// Pairing an iPhone or iPad that may not have Trail yet: the pairing link's QR opens Trail
    /// there, or sends to the install page when it is not installed. The QR itself shows in the
    /// pairing sheet, whose window holds the one-time secret.
    private var iosAppSection: some View {
        let canPair = controller.status.map { $0.enabled && $0.listening } ?? false
        return Section("remote.ios_app.title") {
            SettingsRow(title: "remote.ios_app.help") {
                Image(symbol: "trail.qr-code")
                    .foregroundStyle(.secondary)
            } trailing: {
                Button("remote.pair_action") {
                    openPairingSheet()
                }
                .disabled(!canPair || controller.isChanging)
            }
        }
    }

    private func networkDetailsPopover(_ status: TrailRemoteAccessStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("remote.this_mac")
                .font(.headline)
            VStack(alignment: .leading, spacing: 2) {
                Text("remote.addresses")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(
                    status.addresses.isEmpty
                        ? String(localized: "remote.no_addresses")
                        : status.addresses.map { "\($0):\(status.port)" }.joined(separator: "\n")
                )
                .font(.callout.monospacedDigit())
                .textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("remote.fingerprint")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(verbatim: Self.shortFingerprint(status.fingerprint))
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .help(Text(verbatim: Self.grouped(status.fingerprint)))
            }
        }
        .padding(14)
        .frame(width: 240, alignment: .leading)
    }

    private func requestsSection(_ status: TrailRemoteAccessStatus) -> some View {
        Section("remote.requests") {
            ForEach(status.pendingRequests, id: \.requestID) { request in
                SettingsRow(
                    verbatimTitle: request.deviceName,
                    subtitle: request.kind == .nearby ? "remote.request_nearby" : "remote.request_link"
                ) {
                    Image(symbol: request.deviceModel.hasPrefix("iPad") ? "trail.tablet" : "trail.iphone")
                        .foregroundStyle(.tint)
                } trailing: {
                    Button("remote.review") { reviewRequest(request.requestID) }
                }
                .task(id: request.requestID) {
                    if request.kind == .link { await controller.markShown(requestID: request.requestID) }
                }
            }
        }
    }

    private func clientsSection(_ status: TrailRemoteAccessStatus) -> some View {
        let canPair = status.listening && !controller.isChanging
        return Section {
            if status.clients.isEmpty {
                SettingsRow(
                    title: "remote.no_clients_title",
                    subtitle: "remote.no_clients_subtitle"
                ) {
                    Image(symbol: "trail.connect-phone")
                        .foregroundStyle(.secondary)
                } trailing: {
                    Button("remote.pair_action") {
                        openPairingSheet()
                    }
                    .disabled(!canPair)
                }
            } else {
                ForEach(status.clients, id: \.clientID) { client in
                    clientRow(client)
                }
            }
        } header: {
            SettingsSectionHeader(
                actionTitle: (!status.clients.isEmpty && status.listening) ? "remote.pair_action" : nil,
                action: (!status.clients.isEmpty && status.listening) ? { openPairingSheet() } : nil
            ) {
                Text("remote.clients")
            }
        }
    }

    private func clientRow(_ client: TrailRemoteClient) -> some View {
        let subtitle: LocalizedStringResource = if let seen = client.lastSeenAt {
            "remote.last_seen \(seen.formatted(.relative(presentation: .named)))"
        } else {
            "remote.never_seen"
        }

        return SettingsRow(
            verbatimTitle: client.deviceName,
            subtitle: subtitle
        ) {
            Image(symbol: client.deviceModel.hasPrefix("iPad") ? "trail.tablet" : "trail.iphone")
                .foregroundStyle(.secondary)
        } trailing: {
            Menu {
                Button("remote.revoke", role: .destructive) {
                    revoking = client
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

    private func openPairingSheet() {
        guard !controller.isChanging else { return }
        showPairingSheet = true
        Task { await controller.startQRPairing() }
    }

    private func copyPairingLink() async -> Bool {
        // The link's secret is issued now, apart from the QR's.
        guard let link = await controller.startLinkPairing() else { return false }
        copiedChangeCount = Self.copyConcealed(link.pairingURL)
        copiedLinkExpiry = link.expiresAt
        return true
    }

    @discardableResult
    static func copyConcealed(_ link: String) -> Int {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(link, forType: .string)
        // nspasteboard.org markers: clipboard managers neither show nor keep it.
        pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pasteboard.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        return pasteboard.changeCount
    }

    /// First 16 hex chars in groups of four (`7fc6 26b1 22de 189c`), matching what Trail Mobile
    /// shows when confirming a pairing link.
    static func shortFingerprint(_ fingerprint: String) -> String {
        grouped(String(fingerprint.prefix(16)))
    }

    /// `ab12 cd34 …`, so a person can compare it with the device.
    static func grouped(_ fingerprint: String) -> String {
        stride(from: 0, to: fingerprint.count, by: 4).map { offset in
            let start = fingerprint.index(fingerprint.startIndex, offsetBy: offset)
            let end = fingerprint.index(start, offsetBy: 4, limitedBy: fingerprint.endIndex) ?? fingerprint.endIndex
            return String(fingerprint[start..<end])
        }.joined(separator: " ")
    }
}

/// Modal QR pairing sheet opened from Settings › Remote ("Pair…").
/// Keeps the sheet window out of screen sharing while visible and issues a separate one-time
/// concealed link when the user chooses Copy Link.
private struct RemotePairingModalSheet: View {
    @Bindable var controller: RemoteAccessController
    let onCopyLink: () async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var copiedLink = false
    @State private var sawSession = false

    var body: some View {
        VStack(spacing: 16) {
            Text("remote.qr_title")
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text("remote.qr_help")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if let session = controller.qrSession, session.expiresAt > Date(),
               let qrImage = PairingQRCode.image(session.pairingURL) {
                Image(decorative: qrImage, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 176, height: 176)
                    .padding(10)
                    .background(.white, in: .rect(cornerRadius: 10))
                    .accessibilityLabel(Text("remote.qr_label"))

                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let seconds = max(0, Int(session.expiresAt.timeIntervalSince(context.date).rounded()))
                    Text("remote.qr_expires \(seconds)")
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                RoundedRectangle(cornerRadius: 10)
                    .fill(.quaternary.opacity(0.4))
                    .frame(width: 196, height: 196)
                    .overlay {
                        ProgressView()
                            .controlSize(.small)
                    }
            }

            HStack(spacing: 10) {
                Button {
                    Task {
                        if await onCopyLink() {
                            copiedLink = true
                        }
                    }
                } label: {
                    // Fixed 14×14 icon box: `doc.on.doc` and `checkmark` differ in height,
                    // which would otherwise make the fixedSize sheet jump by ~2 pt on click.
                    HStack(spacing: 6) {
                        Image(systemName: copiedLink ? "checkmark" : "doc.on.doc")
                            .frame(width: 14, height: 14)
                        Text(copiedLink ? LocalizedStringResource("remote.link_copied") : "remote.copy_link")
                    }
                }
                .disabled(controller.qrSession == nil)
                .help(Text("remote.copy_link_help"))

                Spacer()

                Button("action.close") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 360)
        .fixedSize(horizontal: false, vertical: true)
        // The QR is a credential: keep this sheet out of screen capture and sharing while it shows.
        .hiddenFromScreenSharing()
        .task(id: controller.qrSession?.sessionID) {
            guard let session = controller.qrSession else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, session.expiresAt.timeIntervalSinceNow)))
            } catch {
                DesktopLog.runtime.debug("Pairing QR expiry cancelled")
                return
            }
            guard !Task.isCancelled, session.sessionID == controller.qrSession?.sessionID else { return }
            controller.closeQRPairing()
        }
        .task(id: copiedLink) {
            guard copiedLink else { return }
            try? await Task.sleep(for: .seconds(2))
            copiedLink = false
        }
        .onChange(of: controller.qrSession?.sessionID, initial: true) { _, sessionID in
            if sessionID != nil {
                sawSession = true
            } else if sawSession {
                dismiss()
            }
        }
        .onChange(of: controller.isChanging) { _, changing in
            if !changing, !sawSession, controller.qrSession == nil {
                dismiss()
            }
        }
    }
}

/// The QR code of a link, one pixel per module.
enum PairingQRCode {
    static func image(_ text: String) -> CGImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}

/// Compact macOS alert-style pairing approval dialog: verification code in a subtle capsule and
/// full-width 50/50 `.large` buttons. Allow intentionally has no `.defaultAction` shortcut so
/// Return cannot approve without comparing the code.
struct RemotePairingApprovalSheet: View {
    let request: TrailRemotePairingRequest
    let decide: (Bool) -> Void
    /// Allow stays off for a moment after a request shows: the window may open under the pointer
    /// without the person asking, and a click aimed at something else must not grant access.
    @State private var allowEnabled = false
    static let allowDelay: Duration = .seconds(1)

    private var instructions: LocalizedStringResource {
        if request.kind != .nearby { return "remote.approval_help" }
        return request.isVerifiedNearby ? "remote.nearby_allow_help" : "remote.nearby_code_help"
    }

    var body: some View {
        VStack(spacing: 14) {
            Image(symbol: request.deviceModel.hasPrefix("iPad") ? "trail.tablet" : "trail.iphone")
                .font(.system(size: 38))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text("remote.approval_title \(request.deviceName)")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(instructions)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 2) {
                    Text(request.kind == .nearby ? LocalizedStringResource("remote.request_nearby") : "remote.request_link")
                    if let origin = request.origin {
                        Text("remote.approval_origin \(origin)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
            }

            if request.isVerifiedNearby {
                HStack {
                    Image(symbol: "trail.success-fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text("remote.nearby_verified")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.headline)
            } else {
                Text(verbatim: Self.spaced(request.confirmationCode))
                    .font(.system(size: 32, weight: .semibold, design: .monospaced))
                    .accessibilityLabel(Text("remote.pairing_code"))
                    .accessibilityValue(Text(verbatim: Self.spoken(request.confirmationCode)))
                    .privacySensitive()
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
            }

            HStack(spacing: 10) {
                Button(role: .cancel) { decide(false) } label: {
                    Text("remote.refuse")
                        .frame(maxWidth: .infinity)
                }
                .keyboardShortcut(.cancelAction)

                Button { decide(true) } label: {
                    Text("remote.allow")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!Self.canAllow(request, delayElapsed: allowEnabled))
            }
            .controlSize(.large)
            .padding(.top, 4)
        }
        .task(id: request.requestID) {
            allowEnabled = false
            do {
                try await Task.sleep(for: Self.allowDelay)
                allowEnabled = !Task.isCancelled
            } catch {
                DesktopLog.runtime.debug("Pairing approval delay cancelled")
            }
        }
        .padding(24)
        .frame(width: 316)
        .fixedSize(horizontal: false, vertical: true)
    }

    static func canAllow(_ request: TrailRemotePairingRequest, delayElapsed: Bool) -> Bool {
        delayElapsed && (request.isVerifiedNearby || (request.kind == .link && request.hasDisplayCode))
    }

    static func spoken(_ code: String) -> String {
        code.map(String.init).joined(separator: " ")
    }

    /// Two groups of three, including leading zeros.
    static func spaced(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return "\(code.prefix(3)) \(code.suffix(3))"
    }
}
