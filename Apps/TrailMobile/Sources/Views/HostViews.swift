import SwiftUI
import TrailClient

/// How a paired Mac's connection reads: a colored dot and a word, as the device list's footer
/// and Settings show it.
struct HostStatusPresentation {
    let title: LocalizedStringResource
    let color: Color
    /// The connection is still being worked on: the dot breathes.
    let isWorking: Bool

    init(_ state: HostConnectionState) {
        switch state {
        case .connecting:
            self.init(title: "host.status.connecting", color: .orange, isWorking: true)
        case .connected:
            self.init(title: "host.status.connected", color: .green, isWorking: false)
        case .incompatible:
            self.init(title: "host.status.incompatible", color: .orange, isWorking: false)
        case .unreachable:
            self.init(title: "host.status.unreachable", color: .red, isWorking: false)
        case .revoked:
            self.init(title: "host.status.revoked", color: .red, isWorking: false)
        }
    }

    private init(title: LocalizedStringResource, color: Color, isWorking: Bool) {
        self.title = title
        self.color = color
        self.isWorking = isWorking
    }
}

/// The dot and word of a Mac's connection.
struct HostStatusLabel: View {
    let state: HostConnectionState

    var body: some View {
        let status = HostStatusPresentation(state)
        HStack(spacing: 8) {
            Circle()
                .fill(status.color)
                .frame(width: 7, height: 7)
                .symbolEffectPulse(status.isWorking)
            Text(status.title)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}

/// The breathing of a dot while a connection is being worked on; still with Reduce Motion (the
/// word beside it says the same).
private struct PulseModifier: ViewModifier {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func body(content: Content) -> some View {
        if active, !reduceMotion {
            content.phaseAnimator([1.0, 0.3]) { content, opacity in
                content.opacity(opacity)
            } animation: { _ in .easeInOut(duration: 0.8) }
        } else {
            content
        }
    }
}

private extension View {
    func symbolEffectPulse(_ active: Bool) -> some View { modifier(PulseModifier(active: active)) }
}

/// What can be done with a paired Mac, in its row in Settings.
struct HostActions: View {
    @Environment(RemoteStore.self) private var store
    let host: RemoteHost
    @Binding var forgetting: RemoteHost?

    var body: some View {
        if case .revoked = host.state {
            Button("host.pairAgain", systemImage: "qrcode.viewfinder") { store.pairAgain(host) }
        } else if !host.isUp {
            Button("host.reconnect", systemImage: "arrow.clockwise") { store.reconnect(host) }
        }
        Button("settings.mac.forget", systemImage: "trash", role: .destructive) { forgetting = host }
    }
}

/// The (i) of a Mac that is not connected, in its row in Settings: opens why and what helps
/// (`HostNotice`). A Mac that is connected or connecting has nothing to explain.
struct HostNoticeButton: View {
    let host: RemoteHost
    @State private var showsNotice = false

    var body: some View {
        switch host.state {
        case .connecting, .connected:
            EmptyView()
        case .unreachable, .incompatible, .revoked:
            Button("host.notice.show", systemImage: "info.circle") { showsNotice = true }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .popover(isPresented: $showsNotice) {
                    HostNotice(host: host) { showsNotice = false }
                        .padding()
                        .frame(idealWidth: 320)
                        .presentationCompactAdaptation(.popover)
                }
        }
    }
}

/// Why a paired Mac is not connected and the one thing that helps, in words: what its (i) in
/// Settings opens, and what the device list says when it is the only Mac. Nil while the Mac is
/// connected or connecting.
struct HostProblem {
    let title: LocalizedStringResource
    let detail: LocalizedStringResource
    let symbol: String
    let actionTitle: LocalizedStringResource
    private let pairsAgain: Bool

    @MainActor
    init?(_ host: RemoteHost, isOnNetwork: Bool) {
        switch host.state {
        case .connecting, .connected:
            return nil
        case .unreachable:
            // Bonjour tells whether the Mac is here at all: away, or here with Trail not answering.
            title = "mac.unreachable"
            detail = isOnNetwork ? "host.notice.unreachable.trail" : "host.notice.unreachable.away"
            symbol = isOnNetwork ? "desktopcomputer.trianglebadge.exclamationmark" : "wifi.exclamationmark"
            actionTitle = "action.retry"
            pairsAgain = false
        case .incompatible:
            title = "host.notice.incompatible.title"
            detail = "host.notice.incompatible"
            symbol = "arrow.triangle.2.circlepath"
            actionTitle = "action.retry"
            pairsAgain = false
        case .revoked:
            title = "host.notice.revoked.title \(ThisDevice.model)"
            detail = "host.notice.revoked"
            symbol = "lock.slash"
            actionTitle = "host.pairAgain"
            pairsAgain = true
        }
    }

    @MainActor
    func act(on host: RemoteHost, in store: RemoteStore) {
        if pairsAgain { store.pairAgain(host) } else { store.reconnect(host) }
    }
}

private extension HostConnectionState {
    var isUnreachable: Bool {
        if case .unreachable = self { true } else { false }
    }
}

/// Why a Mac's devices cannot be used now and what helps, in place of a bare "unreachable".
struct HostNotice: View {
    @Environment(RemoteStore.self) private var store
    let host: RemoteHost
    /// Called once an action of the notice was taken, for what presents it to close.
    var acted: () -> Void = {}

    var body: some View {
        if host.state.isUnreachable, store.nearbySearch == .denied {
            // Local Network off reaches no Mac at all: that comes before any other cause.
            LocalNetworkNotice()
        } else if let problem = HostProblem(host, isOnNetwork: store.isOnNetwork(host)) {
            notice(problem.title, detail: problem.detail, symbol: problem.symbol) {
                Button(problem.actionTitle) { problem.act(on: host, in: store); acted() }
            }
        }
    }

    private func notice(
        _ title: LocalizedStringResource,
        detail: LocalizedStringResource,
        symbol: String,
        @ViewBuilder action: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.subheadline.weight(.semibold))
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: symbol).foregroundStyle(.orange)
            }
            action()
                .buttonStyle(.glass)
                .controlSize(.small)
        }
    }
}

extension View {
    /// Asks before forgetting a Mac: its devices go away and it has to pair again.
    func forgetMacConfirmation(_ forgetting: Binding<RemoteHost?>) -> some View {
        modifier(ForgetMacConfirmation(forgetting: forgetting))
    }
}

/// An alert, centered: a confirmation dialog attached to the Settings sheet popped over from the
/// middle of the sheet on iPad, far from the row.
private struct ForgetMacConfirmation: ViewModifier {
    @Environment(RemoteStore.self) private var store
    @Binding var forgetting: RemoteHost?

    func body(content: Content) -> some View {
        content.alert(
            Text("settings.mac.forget.title \(forgetting?.name ?? "")"),
            isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }),
            presenting: forgetting
        ) { host in
            Button("settings.mac.forget", role: .destructive) {
                store.forgetMac(host)
                forgetting = nil
            }
            Button("action.cancel", role: .cancel) {}
        } message: { _ in
            Text("settings.mac.forget.confirm")
        }
    }
}
