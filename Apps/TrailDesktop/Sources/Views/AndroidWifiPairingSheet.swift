import SwiftUI
import TrailClient
import TrailMirror

struct AndroidWifiPairingSheet: View {
    @Bindable var controller: DevicePairingController

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("pairing.title")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            if let sheet = controller.sheet {
                if showsPicker(sheet) {
                    Picker("pairing.method", selection: Binding(
                        get: { controller.method },
                        set: { method in Task { await controller.select(method: method) } }
                    )) {
                        Text("pairing.qr").tag(PhysicalDevicePairingMethod.qr)
                        Text("pairing.code").tag(PhysicalDevicePairingMethod.code)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                content(sheet)
                HStack {
                    Spacer()
                    actions(sheet)
                }
            }
        }
        .padding(24)
        .frame(width: 360)
    }

    private func showsPicker(_ sheet: DesktopPairingSheetState) -> Bool {
        switch sheet {
        case .choosing, .waitingForScan, .enteringCode, .failed, .expired: true
        default: false
        }
    }

    @ViewBuilder
    private func content(_ sheet: DesktopPairingSheetState) -> some View {
        switch sheet {
        case .choosing:
            ProgressView().controlSize(.small)
        case let .waitingForScan(qr, _):
            Text("pairing.android_settings")
            Text("pairing.scan")
            Image(nsImage: qr)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: 180, height: 180)
                .accessibilityHidden(true)
                .frame(maxWidth: .infinity)
        case .enteringCode:
            Text("pairing.android_settings")
            Text("pairing.show_code")
            SecureField("pairing.code", text: $controller.codeText)
            DisclosureGroup("pairing.manual") {
                TextField("pairing.address", text: $controller.addressText)
            }
        case .working:
            ProgressView("pairing.working").controlSize(.small)
        case .needsAddress:
            Text("pairing.connection_address")
            TextField("pairing.address", text: $controller.addressText)
        case let .connected(deviceID):
            Label {
                if let name = deviceID.flatMap(controller.deviceName) {
                    Text("pairing.connected \(name)")
                } else {
                    Text("pairing.connected_generic")
                }
            } icon: {
                Image(symbol: "trail.success-fill").foregroundStyle(.green)
            }
        case let .failed(guidance):
            Text(guidance.message)
        case .expired:
            Text("pairing.expired")
        }
    }

    @ViewBuilder
    private func actions(_ sheet: DesktopPairingSheetState) -> some View {
        switch sheet {
        case .connected:
            Button("action.close") { controller.dismiss() }
                .keyboardShortcut(.defaultAction)
        default:
            Button("action.cancel") { controller.dismiss() }
                .keyboardShortcut(.cancelAction)
            switch sheet {
            case .enteringCode:
                Button("pairing.submit") { Task { await controller.submitCode() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(controller.codeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            case .needsAddress:
                Button("wifi.connection.connect") { Task { await controller.connect() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(controller.addressText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            case let .failed(guidance):
                if guidance.action == .openLocalNetworkSettings {
                    Button("wifi.connection.open_settings") { controller.openLocalNetworkSettings() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("wifi.connection.retry") { Task { await controller.retry() } }
                }
            case .expired:
                Button("pairing.new_qr") { Task { await controller.newQRCode() } }
            default:
                EmptyView()
            }
        }
    }
}
