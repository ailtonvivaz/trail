import SwiftUI
import TrailClient

/// How the Run goes, where it runs, and Run or Stop.
struct ScenarioRunBar: View {
    @Bindable var controller: ScenarioController

    var body: some View {
        HStack(spacing: 8) {
            status.lineLimit(1)
            Spacer(minLength: 8)
            if controller.url == nil {
                if let name = controller.run?.device.name { Text(verbatim: name).foregroundStyle(.secondary).lineLimit(1) }
            } else {
                devicePicker
            }
            if controller.isRunning {
                Button("scenario.stop", systemImage: "stop.fill", action: controller.stop)
                    .disabled(controller.isStopping)
                    .keyboardShortcut(".", modifiers: .command)
            } else if controller.url != nil {
                Button("scenario.run", systemImage: "play.fill", action: controller.requestRun)
                    .buttonStyle(.borderedProminent)
                    .disabled(!controller.canRun)
                    .keyboardShortcut("r", modifiers: .command)
            }
        }
        .labelStyle(.titleAndIcon)
        .controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var devicePicker: some View {
        Picker("scenario.device", selection: Binding(
            get: { controller.deviceID ?? "" },
            set: { controller.choose($0) }
        )) {
            if controller.deviceID == nil { Text("scenario.device.none").tag("") }
            let devices = controller.devices
            ForEach(ScenarioController.DeviceFit.allCases, id: \.self) { fit in
                let matching = devices.filter { controller.fit(of: $0) == fit }
                if !matching.isEmpty {
                    Section {
                        ForEach(matching) { Text(verbatim: $0.name).tag($0.id) }
                    } header: {
                        Text(fit.title)
                    }
                }
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .disabled(controller.isRunning || controller.isStarting)
    }

    /// Where the Run is, in one line; nothing before the first one.
    @ViewBuilder
    private var status: some View {
        if let run = controller.run {
            switch run.verdict {
            case "running":
                Text("scenario.progress \(run.position) \(run.steps.count)").monospacedDigit()
            case "passed":
                Label("scenario.result.passed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case "cancelled":
                Label("scenario.result.stopped", systemImage: "stop.circle").foregroundStyle(.secondary)
            default:
                if let failed = run.steps.first(where: { $0.verdict == "failed" }) {
                    Label("scenario.result.failed_at \(failed.index + 1)", systemImage: "xmark.circle.fill").foregroundStyle(.red)
                } else {
                    Label("scenario.result.failed", systemImage: "xmark.circle.fill").foregroundStyle(.red)
                }
            }
        }
    }
}

extension ScenarioController.DeviceFit {
    var title: LocalizedStringResource {
        switch self {
        case .hasApp: "scenario.devices.with_app"
        case .noApp: "scenario.devices.without_app"
        case .unknown: "scenario.devices.unchecked"
        case .off: "scenario.devices.off"
        }
    }
}

extension TrailScenarioRun {
    /// The step it is on, counted from one.
    var position: Int {
        let current = steps.firstIndex { $0.verdict == "running" } ?? steps.firstIndex { $0.verdict == "pending" } ?? steps.count - 1
        return min(current + 1, max(steps.count, 1))
    }
}
