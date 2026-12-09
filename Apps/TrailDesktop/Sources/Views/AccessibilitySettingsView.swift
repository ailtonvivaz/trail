import SwiftUI

struct AccessibilitySettingsView: View {
    @Bindable var controller: AccessibilitySettingsController

    var body: some View {
        content
            .errorAlert(error: controller.presentedError) { controller.presentedError = nil }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.presentationState {
        case .idle, .loading:
            ContentUnavailableView {
                Label("accessibility.settings.loading", systemImage: "gearshape")
            } actions: {
                ProgressView().controlSize(.small)
            }
        case let .unavailable(error):
            unavailable(error: error)
        case let .failed(error):
            failed(error: error)
        case .ready:
            if let current = controller.current {
                settingsForm(current)
            } else {
                ContentUnavailableView("accessibility.settings.empty", systemImage: "gearshape")
            }
        }
    }

    /// The device's settings grouped as iOS Settings groups them; the mirror-only vision
    /// simulation keeps a group of its own, so nobody takes it for a device setting. Only the
    /// settings the device's platform has are in its catalog, so a setting the platform lacks
    /// (button shapes on Android, display size on iOS) never shows.
    private func settingsForm(_ settings: DesktopAccessibilitySettings) -> some View {
        Form {
            if controller.capability?.isDegraded == true {
                Section {
                    Label("accessibility.settings.degraded", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
            }

            settingsSection(nil, keys: [.appearance], in: settings)
            settingsSection(
                "accessibility.section.text",
                keys: [.textSize, .displaySize, .boldText],
                in: settings
            )
            settingsSection(
                "accessibility.section.vision",
                keys: [.increaseContrast, .reduceTransparency, .buttonShapes, .invertColors, .colorFilter],
                in: settings
            )

            VisualAccessibilitySettingsSection(filter: VisualAccessibilityFilterState.shared)

            settingsSection("accessibility.section.motion", keys: [.reduceMotion], in: settings)
            settingsSection(nil, keys: Self.ungroupedKeys, in: settings)
        }
        .formStyle(.grouped)
        .safeAreaBar(edge: .bottom) {
            HStack(spacing: 8) {
                Button("accessibility.settings.restore") { controller.restore() }
                    .disabled(!controller.hasConfirmedChanges || controller.isRestoring)
                Spacer()
                if controller.mutatingKey != nil || controller.isRestoring {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private static let groupedKeys: Set<DesktopAccessibilitySettingKey> = [
        .appearance, .textSize, .displaySize, .boldText, .increaseContrast, .reduceTransparency,
        .buttonShapes, .invertColors, .colorFilter, .reduceMotion,
    ]
    private static let ungroupedKeys = DesktopAccessibilitySettingKey.allCases.filter { !groupedKeys.contains($0) }

    /// The settings the device reports among `keys`, in that order. The daemon's notes about
    /// them (native setting names, API levels) are for CLI and MCP readers, not shown here:
    /// they read as noise to a person.
    @ViewBuilder
    private func settingsSection(
        _ title: LocalizedStringResource?,
        keys: [DesktopAccessibilitySettingKey],
        in settings: DesktopAccessibilitySettings
    ) -> some View {
        let rows = keys.compactMap { key -> (DesktopAccessibilitySettingState, DesktopAccessibilitySettingDescriptor)? in
            guard let state = settings.settings.first(where: { $0.key == key }),
                  let descriptor = settings.descriptor(for: key) else { return nil }
            return (state, descriptor)
        }
        if !rows.isEmpty {
            Section {
                ForEach(rows, id: \.0.key) { state, descriptor in
                    settingRow(state: state, descriptor: descriptor)
                }
            } header: {
                if let title { Text(title) }
            }
        }
    }

    @ViewBuilder
    private func settingRow(
        state: DesktopAccessibilitySettingState,
        descriptor: DesktopAccessibilitySettingDescriptor
    ) -> some View {
        if !state.supported {
            LabeledContent {
                Text("accessibility.setting.unavailable")
                    .foregroundStyle(.secondary)
            } label: {
                Text(state.key.localizedTitle)
            }
        } else {
            switch descriptor.kind {
            case .toggle:
                PendingToggle(
                    isOn: state.value == "on",
                    pending: controller.pendingValue(for: state.key).map { $0 == "on" },
                    set: { enabled in
                        controller.requestMutation(key: state.key, value: enabled ? "on" : "off")
                    }
                ) {
                    Text(state.key.localizedTitle)
                }
                .disabled(controller.mutatingKey != nil || controller.isRestoring)
            case .choice:
                if state.key == .textSize || state.key == .displaySize {
                    AccessibilityStepsRow(
                        state: state,
                        descriptor: descriptor,
                        pendingValue: controller.pendingValue(for: state.key),
                        isDisabled: (controller.mutatingKey != nil && controller.mutatingKey != state.key)
                            || controller.isRestoring,
                        mutate: { value in
                            controller.requestMutation(key: state.key, value: value)
                        }
                    )
                } else {
                    Picker(
                        state.key.localizedTitle,
                        selection: Binding(
                            get: { state.value ?? descriptor.acceptedValues.first ?? "" },
                            set: { controller.requestMutation(key: state.key, value: $0) }
                        )
                    ) {
                        ForEach(descriptor.acceptedValues, id: \.self) { value in
                            if let symbol = accessibilitySettingValueSymbol(value) {
                                Label { accessibilitySettingValueText(value, key: state.key) } icon: {
                                    Image(systemName: symbol)
                                }
                                .tag(value)
                            } else {
                                accessibilitySettingValueText(value, key: state.key).tag(value)
                            }
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(controller.mutatingKey != nil || controller.isRestoring)
                }
            }
        }
    }

    private func unavailable(error: PresentationError) -> some View {
        ContentUnavailableView {
            Label("accessibility.unavailable", systemImage: "nosign")
        } description: {
            Text(error.localizationKey)
        }
    }

    private func failed(error: PresentationError) -> some View {
        ContentUnavailableView {
            Label("accessibility.settings.failed", systemImage: "exclamationmark.triangle")
        } description: {
            Text(error.localizationKey)
        }
    }
}

/// A setting whose values are the platform's ordered steps (text size, display size): a slider
/// over the steps with the current step shown as the platform names it.
private struct AccessibilityStepsRow: View {
    let state: DesktopAccessibilitySettingState
    let descriptor: DesktopAccessibilitySettingDescriptor
    let pendingValue: String?
    let isDisabled: Bool
    let mutate: (String) -> Void
    @State private var draftIndex: Double = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                accessibilitySettingValueText(selectedValue, key: state.key)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } label: {
                Text(state.key.localizedTitle)
            }
            Slider(
                value: $draftIndex,
                in: 0...Double(max(0, descriptor.acceptedValues.count - 1)),
                step: 1
            ) {
                Text(state.key.localizedTitle)
            } minimumValueLabel: {
                Text(verbatim: "A").font(.caption)
            } maximumValueLabel: {
                Text(verbatim: "A").font(.title3)
            }
            .labelsHidden()
            .onChange(of: draftIndex) { _, index in
                let bounded = min(max(Int(index.rounded()), 0), descriptor.acceptedValues.count - 1)
                guard descriptor.acceptedValues.indices.contains(bounded) else { return }
                mutate(descriptor.acceptedValues[bounded])
            }
        }
        .disabled(isDisabled || descriptor.acceptedValues.isEmpty)
        .onAppear(perform: synchronizeDraft)
        .onChange(of: state.value) { _, _ in synchronizeDraft() }
        .onChange(of: pendingValue) { _, _ in synchronizeDraft() }
    }

    private var selectedValue: String {
        guard !descriptor.acceptedValues.isEmpty else { return "" }
        let index = min(max(Int(draftIndex.rounded()), 0), descriptor.acceptedValues.count - 1)
        return descriptor.acceptedValues[index]
    }

    private func synchronizeDraft() {
        // Keep the live thumb where the person dragged it while intermediate ticks are still confirming.
        guard pendingValue == nil,
              let value = state.value,
              let index = descriptor.acceptedValues.firstIndex(of: value)
        else { return }
        let target = Double(index)
        if draftIndex != target {
            draftIndex = target
        }
    }
}

private func accessibilitySettingValueSymbol(_ value: String) -> String? {
    switch value {
    case "light": "sun.max"
    case "dark": "moon"
    default: nil
    }
}

/// A value as the user reads it. Words Trail names (on, dark, grayscale) are localized; the
/// platform's own steps (iOS `L`, `AX1`; Android `1.15x`, a density) are data, shown verbatim —
/// a density with its unit.
private func accessibilitySettingValueText(
    _ value: String,
    key: DesktopAccessibilitySettingKey
) -> Text {
    if let title = accessibilitySettingValueTitle(value) { return Text(title) }
    if key == .displaySize { return Text(verbatim: "\(value) dpi") }
    return Text(verbatim: value)
}

private func accessibilitySettingValueTitle(_ value: String) -> LocalizedStringResource? {
    switch value {
    case "on": "value.on"
    case "off": "value.off"
    case "light": "value.light"
    case "dark": "value.dark"
    case "none": "value.none"
    case "grayscale": "value.grayscale"
    case "protanopia": "value.protanopia"
    case "deuteranopia": "value.deuteranopia"
    case "tritanopia": "value.tritanopia"
    default: nil
    }
}
