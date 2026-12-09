import SwiftUI

/// A switch whose change takes a round trip to the device: it moves the moment it is clicked, and
/// a small spinner right before it says the device is still applying it. Without that a click
/// looks ignored for the second the daemon takes. Any inspector switch that
/// waits on the daemon should use it.
struct PendingToggle<Label: View>: View {
    /// What the device reports.
    let isOn: Bool
    /// The value the person moved it to, while the device applies it; nil when nothing is pending.
    let pending: Bool?
    let set: (Bool) -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        LabeledContent {
            // The spinner floats just before the switch, centered on it, and never takes room:
            // it is taller than the switch and would push the row down.
            Toggle(isOn: Binding(get: { pending ?? isOn }, set: set)) { label() }
                .labelsHidden()
                .toggleStyle(.switch)
                .overlay(alignment: .leading) {
                    if pending != nil {
                        ProgressView()
                            .controlSize(.small)
                            .fixedSize()
                            .frame(width: 0)
                            .offset(x: -14)
                    }
                }
        } label: {
            label()
        }
    }
}

/// `PendingToggle`'s switch alone, for a row that draws its own icon and title (`SettingsRow`): it
/// moves on click to the value the person chose while the change applies, and the spinner floats just
/// before it, centred, without taking room. Size comes from the container: put it in a grouped `Form`.
struct PendingSwitch: View {
    /// What the system reports.
    let isOn: Bool
    /// The value the person moved it to, while it applies; nil when nothing is pending.
    let pending: Bool?
    var disabled = false
    /// Spoken by VoiceOver; the visible title is the row's.
    let accessibilityLabel: String
    let set: (Bool) -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { pending ?? isOn }, set: set)) {
            Text(verbatim: accessibilityLabel)
        }
        .labelsHidden()
        .toggleStyle(.switch)
        .disabled(disabled || pending != nil)
        .overlay(alignment: .leading) {
            if pending != nil {
                ProgressView().controlSize(.small).fixedSize().frame(width: 0).offset(x: -14)
            }
        }
    }
}
