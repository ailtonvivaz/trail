import SwiftUI
import TrailClient
import TrailMirror

/// Presents just the conditions the selected traffic can apply.
struct NetworkConditionSection: View {
    let availability: NetworkConditionAvailability
    @Bindable var controller: NetworkConditionController

    @State private var isCustomPresented = false

    private static let presets: [NetworkConditionProfile] = [.unlimited, .wifi, .fourG, .threeG, .edge, .offline]

    var body: some View {
        Section {
            Picker(selection: selection) {
                if availability.isAppConnectivity {
                    Text("network.condition.app.default").tag(NetworkConditionProfile.unlimited)
                    Text(NetworkConditionProfile.offline.title).tag(NetworkConditionProfile.offline)
                } else {
                    ForEach(Self.presets, id: \.self) { profile in
                        Text(profile.title).tag(profile)
                    }
                    Divider()
                    Text("network.condition.profile.custom").tag(NetworkConditionProfile.custom)
                }
            } label: {
                HStack(spacing: 6) {
                    Text("network.condition")
                    if controller.isPending {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .pickerStyle(.menu)
            .disabled(!isAvailable || controller.isPending || controller.condition == nil)
            .accessibilityIdentifier("network.condition.profile")

            if isAvailable, !availability.isAppConnectivity,
               let condition = controller.condition, condition.profile != .unlimited {
                details(condition)
            }

            if isAvailable, let error = controller.error {
                Label {
                    Text(error.localizationKey)
                } icon: {
                    Image(symbol: "trail.warning-fill")
                }
                .foregroundStyle(.orange)
            }
        } footer: {
            Text(footer)
        }
        .task(id: availability) {
            await controller.follow(trafficID: availability.trafficID)
        }
        .sheet(isPresented: $isCustomPresented) {
            NetworkConditionCustomSheet(initial: controller.condition) { condition in
                Task { await controller.apply(condition) }
            }
        }
    }

    private var isAvailable: Bool { availability.trafficID != nil }

    private var selection: Binding<NetworkConditionProfile> {
        Binding(
            get: { controller.condition?.profile ?? .unlimited },
            set: { profile in
                if profile == .custom {
                    isCustomPresented = true
                } else {
                    Task { await controller.apply(profile: profile) }
                }
            }
        )
    }

    @ViewBuilder
    private func details(_ condition: NetworkCondition) -> some View {
        if condition.offline {
            Label("network.condition.offline_detail", symbol: "trail.wifi-off")
                .foregroundStyle(.secondary)
        } else {
            LabeledContent("network.condition.down") { Text(bandwidth(condition.downKbps)) }
            LabeledContent("network.condition.up") { Text(bandwidth(condition.upKbps)) }
            LabeledContent("network.condition.latency") {
                Text("network.condition.milliseconds \(condition.latencyMilliseconds)")
            }
            LabeledContent("network.condition.loss") {
                Text(condition.loss, format: .percent.precision(.fractionLength(0 ... 1)))
            }
        }
        if condition.profile == .custom {
            Button("network.condition.custom.edit") { isCustomPresented = true }
                .disabled(controller.isPending)
        }
    }

    private func bandwidth(_ kbps: Int) -> LocalizedStringResource {
        kbps == 0 ? "network.condition.unlimited_bandwidth" : "network.condition.kbps \(kbps)"
    }

    private var footer: LocalizedStringResource {
        switch availability {
        case .available: "network.condition.footer"
        case .appConnectivity: "network.condition.app.footer"
        case .requiresProxyCapture: "network.condition.requires_proxy"
        case .javascriptSource: "network.condition.javascript_source"
        }
    }
}

/// The custom shaping, with the same fields and limits as the CLI's `--down`, `--up`,
/// `--latency` and `--loss`; the contract model validates them. Fields are text read on every
/// keystroke: a value-formatted field only commits when editing ends, and clicking Apply does not
/// end it, so the last field typed would be lost.
private struct NetworkConditionCustomSheet: View {
    let apply: (NetworkCondition) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: NetworkConditionCustomDraft

    init(initial: NetworkCondition?, apply: @escaping (NetworkCondition) -> Void) {
        self.apply = apply
        _draft = State(initialValue: NetworkConditionCustomDraft(seed: initial))
    }

    var body: some View {
        let condition = draft.condition
        NavigationStack {
            Form {
                Section {
                    TextField("network.condition.custom.down", text: $draft.down)
                    TextField("network.condition.custom.up", text: $draft.up)
                    TextField("network.condition.custom.latency", text: $draft.latency)
                    TextField("network.condition.custom.loss", text: $draft.lossPercent)
                } footer: {
                    if condition == nil {
                        Text("network.condition.custom.invalid").foregroundStyle(.red)
                    } else {
                        Text("network.condition.custom.footer")
                    }
                }
            }
            .formStyle(.grouped)
            .multilineTextAlignment(.trailing)
            .navigationTitle(Text("network.condition.custom.title"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("network.condition.custom.apply") {
                        guard let condition = draft.condition else { return }
                        apply(condition)
                        dismiss()
                    }
                    .disabled(condition == nil)
                }
            }
        }
        .frame(minWidth: 360, minHeight: 280)
    }
}

/// The custom sheet's text, read in the user's locale (`1.500` in pt-BR, `1,500` in en).
/// Loss is typed as a percentage and sent as the 0...1 fraction the contract uses.
struct NetworkConditionCustomDraft: Equatable {
    var down: String
    var up: String
    var latency: String
    var lossPercent: String
    var locale: Locale = .autoupdatingCurrent

    init(down: String, up: String, latency: String, lossPercent: String, locale: Locale = .autoupdatingCurrent) {
        self.down = down
        self.up = up
        self.latency = latency
        self.lossPercent = lossPercent
        self.locale = locale
    }

    init(seed: NetworkCondition?, locale: Locale = .autoupdatingCurrent) {
        let seed = seed.flatMap { $0.offline ? nil : $0 }
        let integer = IntegerFormatStyle<Int>(locale: locale)
        self.init(
            down: (seed?.downKbps ?? 0).formatted(integer),
            up: (seed?.upKbps ?? 0).formatted(integer),
            latency: (seed?.latencyMilliseconds ?? 0).formatted(integer),
            lossPercent: ((seed?.loss ?? 0) * 100).formatted(FloatingPointFormatStyle<Double>(locale: locale)),
            locale: locale
        )
    }

    var condition: NetworkCondition? {
        guard let down = integer(down), let up = integer(up), let latency = integer(latency),
              let percent = try? Double(lossPercent.trimmingCharacters(in: .whitespaces), format: .number.locale(locale))
        else { return nil }
        return try? NetworkCondition(
            profile: .custom,
            downKbps: down,
            upKbps: up,
            latencyMilliseconds: latency,
            loss: percent / 100
        )
    }

    private func integer(_ text: String) -> Int? {
        try? Int(text.trimmingCharacters(in: .whitespaces), format: .number.locale(locale))
    }
}

private extension NetworkConditionProfile {
    var title: LocalizedStringResource {
        switch self {
        case .unlimited: "network.condition.profile.unlimited"
        case .wifi: "network.condition.profile.wifi"
        case .fourG: "network.condition.profile.4g"
        case .threeG: "network.condition.profile.3g"
        case .edge: "network.condition.profile.edge"
        case .offline: "network.condition.profile.offline"
        case .custom: "network.condition.profile.custom"
        }
    }
}
