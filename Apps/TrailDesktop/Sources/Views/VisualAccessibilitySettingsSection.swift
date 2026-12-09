import SwiftUI
import TrailClient

struct VisualAccessibilitySettingsSection: View {
    @Bindable var filter: VisualAccessibilityFilterState

    var body: some View {
        Section {
            Picker(
                "accessibility.visual.filter",
                selection: Binding(
                    get: { filter.mode },
                    set: { filter.setMode($0) }
                )
            ) {
                ForEach(VisualAccessibilityMode.allCases) { mode in
                    Text(mode.localizedTitle).tag(mode)
                }
            }
            .pickerStyle(.menu)

            if let levelControl = filter.levelControl {
                VisualAccessibilityLevelRow(
                    control: levelControl,
                    value: levelBinding(for: levelControl)
                )
            }
        } footer: {
            Text("accessibility.visual.hint")
        }
    }

    private func levelBinding(for control: VisualAccessibilityLevelControl) -> Binding<Double> {
        Binding(
            get: { Double(control.value.rawValue) },
            set: { rawValue in
                guard let level = VisualAccessibilityLevel(rawValue: Int(rawValue.rounded())) else {
                    return
                }
                switch control {
                case .severity:
                    filter.setColorSeverity(level)
                case .intensity:
                    filter.setBlurIntensity(level)
                }
            }
        )
    }
}

private struct VisualAccessibilityLevelRow: View {
    let control: VisualAccessibilityLevelControl
    @Binding var value: Double

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                Slider(value: $value, in: 0...10, step: 1)
                    .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))

                Text(fraction, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 36, alignment: .trailing)
            }
            .frame(minWidth: 180)
        } label: {
            Text(control.localizedTitle)
        }
    }

    private var fraction: Double {
        value / 10
    }
}
