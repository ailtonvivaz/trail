import SwiftUI
import TrailMirror

/// How to do a device's next step by hand: a numbered path of steps, what Trail does meanwhile, and one common
/// snag. Trail turns nothing on; the sheet only says where the person does.
struct OnboardingDeviceHelpSheet: View {
    let help: OnboardingPhoneCard.Help
    @Environment(\.dismiss) private var dismiss

    private struct Step {
        var symbol: String
        var text: LocalizedStringResource
    }

    private struct Copy {
        var title: LocalizedStringResource
        var lead: LocalizedStringResource
        var steps: [Step]
        var waiting: LocalizedStringResource
        var snagTitle: LocalizedStringResource
        var snag: LocalizedStringResource
    }

    private var copy: Copy {
        switch help {
        case .developerMode:
            Copy(
                title: "onboarding.help.developer_mode.title",
                lead: "onboarding.help.developer_mode.lead",
                steps: [
                    Step(symbol: "trail.settings", text: "onboarding.help.developer_mode.step1"),
                    Step(symbol: "trail.restart", text: "onboarding.help.developer_mode.step2"),
                    Step(symbol: "trail.device-locked", text: "onboarding.help.developer_mode.step3"),
                ],
                waiting: "onboarding.help.developer_mode.waiting",
                snagTitle: "onboarding.help.developer_mode.snag_title",
                snag: "onboarding.help.developer_mode.snag"
            )
        case .usbDebugging:
            Copy(
                title: "onboarding.help.usb_debugging.title",
                lead: "onboarding.help.usb_debugging.lead",
                steps: [
                    Step(symbol: "trail.info", text: "onboarding.help.usb_debugging.step1"),
                    Step(symbol: "trail.settings", text: "onboarding.help.usb_debugging.step2"),
                    Step(symbol: "trail.permissions", text: "onboarding.phone.detail.allow"),
                ],
                waiting: "onboarding.help.usb_debugging.waiting",
                snagTitle: "onboarding.help.usb_debugging.snag_title",
                snag: "onboarding.help.usb_debugging.snag"
            )
        case let .manufacturerGate(maker):
            Copy(
                title: "onboarding.help.manufacturer_gate.title",
                lead: "onboarding.help.manufacturer_gate.lead \(maker)",
                steps: [
                    Step(symbol: "trail.settings", text: "onboarding.help.manufacturer_gate.step1"),
                    Step(symbol: "square.and.arrow.down", text: "onboarding.help.manufacturer_gate.step2"),
                    Step(symbol: "trail.use", text: "onboarding.help.manufacturer_gate.step3"),
                ],
                waiting: "onboarding.help.manufacturer_gate.waiting",
                snagTitle: "onboarding.help.manufacturer_gate.snag_title",
                snag: "onboarding.help.manufacturer_gate.snag"
            )
        case .usbControl:
            // Two steps: the brand names the options its own way. Waiting and the Samsung snag are shared.
            Copy(
                title: "onboarding.help.usb_control.title",
                lead: "onboarding.help.usb_control.lead",
                steps: [
                    Step(symbol: "trail.settings", text: "onboarding.help.usb_control.step1"),
                    Step(symbol: "square.and.arrow.down", text: "onboarding.help.usb_control.step2"),
                ],
                waiting: "onboarding.help.manufacturer_gate.waiting",
                snagTitle: "onboarding.help.manufacturer_gate.snag_title",
                snag: "onboarding.help.manufacturer_gate.snag"
            )
        }
    }

    var body: some View {
        let copy = copy
        VStack(alignment: .leading, spacing: 6) {
            Text(copy.title).font(.headline)
            Text(copy.lead).font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                // A numbered path down the sheet: every step is one full-width line of text.
                GroupBox {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(copy.steps.enumerated()), id: \.offset) { index, item in
                            stepRow(index + 1, item, last: index == copy.steps.count - 1)
                        }
                    }
                    .padding(.vertical, 4)
                }
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(copy.waiting).font(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup {
                    Text(copy.snag)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text(copy.snagTitle).font(.caption)
                }
            }
            .padding(.vertical, 4)
            HStack {
                Spacer()
                Button("onboarding.help.done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    /// One step: the number in a tinted circle, a line down to the next one, the symbol and the text.
    private func stepRow(_ number: Int, _ step: Step, last: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(spacing: 0) {
                Text(verbatim: "\(number)")
                    .font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(.tint, in: .circle)
                if !last {
                    Rectangle().fill(.separator).frame(width: 1).frame(maxHeight: .infinity)
                }
            }
            Image(symbol: step.symbol)
                .font(.system(size: 14)).foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .accessibilityHidden(true)
            Text(step.text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 1)
                .padding(.bottom, last ? 0 : 14)
        }
    }
}
