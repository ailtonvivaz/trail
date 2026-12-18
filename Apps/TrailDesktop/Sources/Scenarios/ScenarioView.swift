import SwiftUI
import TrailAppUI
import TrailClient

/// An open Scenario: its app, its variables, and its steps or what is wrong in the file. The window's
/// title says its name; how the Run went, where it runs and Run share one bar at the bottom.
struct ScenarioView: View {
    @Bindable var controller: ScenarioController
    let setTitle: (String) -> Void
    @State private var expanded: Set<Int> = []
    @State private var following = ListFollowing()

    var body: some View {
        ScrollViewReader { proxy in
            content
                .modifier(FollowsCurrentStep(current: controller.currentStep, isRunning: controller.isRunning, following: $following) { step in
                    proxy.scrollTo(step, anchor: .center)
                })
                .safeAreaBar(edge: .bottom) {
                    if controller.diagnostics.isEmpty, controller.failure == nil {
                        ScenarioRunBar(controller: controller)
                    }
                }
                .scrollEdgeEffectStyle(.soft, for: .bottom)
        }
        .frame(minWidth: 420, maxWidth: .infinity, minHeight: 440, maxHeight: .infinity)
        .onChange(of: controller.title, initial: true) { _, title in setTitle(title) }
        .onChange(of: controller.devicesKey) { controller.refreshDevices() }
        .onChange(of: failedStep) { _, step in if let step { expanded.insert(step) } }
        .confirmationDialog(
            Text("scenario.erase.title \(controller.pendingErase?.deviceName ?? "")"),
            isPresented: Binding(
                get: { controller.pendingErase != nil },
                set: { if !$0 { controller.pendingErase = nil } }
            ),
            titleVisibility: .visible,
            presenting: controller.pendingErase
        ) { pending in
            Button("scenario.erase.confirm", role: .destructive) { controller.confirmErase(pending) }
            Button("action.cancel", role: .cancel) {}
        } message: { pending in
            Text("scenario.erase.message \(pending.erasesDataFor.formatted(.list(type: .and)))")
        }
    }

    private var failedStep: Int? {
        controller.run?.steps.first { $0.verdict == "failed" }?.index
    }

    @ViewBuilder
    private var content: some View {
        if let failure = controller.failure {
            ContentUnavailableView {
                Label("scenario.window.failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(failure.localizationKey)
            } actions: {
                Button("action.retry", action: controller.retry)
            }
        } else if controller.validation == nil, controller.run == nil {
            ProgressView()
        } else {
            form
        }
    }

    private var form: some View {
        Form {
            if controller.diagnostics.isEmpty {
                if let app = controller.appID {
                    Section {
                        LabeledContent("scenario.app") {
                            HStack(spacing: 6) {
                                // The app's own icon, once the chosen device has it.
                                if let icon = controller.appIcon { ApplicationIcon(icon: icon, size: 16) }
                                Text(verbatim: app).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            }
                        }
                    } footer: {
                        notice
                    }
                }
                deviceNotice
                if !controller.variables.isEmpty { variables }
                steps
            } else {
                diagnostics
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Notices

    @ViewBuilder
    private var notice: some View {
        if let error = controller.actionError {
            Text(error.localizationKey)
        } else if controller.otherRun != nil, let device = controller.device {
            Text("scenario.notice.busy \(device.name)")
        } else if controller.url == nil, let starter = controller.run?.startedBy {
            Text("scenario.notice.started_by \(starter.displayName)")
        } else if let error = controller.run?.error {
            Text(ScenarioFailureWording.run(error)).help(Text(verbatim: error.message))
        } else if !(controller.summary?.erasesDataFor ?? []).isEmpty {
            Text("scenario.notice.erases")
        }
    }

    /// The chosen device is off, or has not the app: said before running. Turn On answers in the same
    /// row: starting, then gone, or why the device did not come up.
    @ViewBuilder
    private var deviceNotice: some View {
        if !controller.isRunning, controller.url != nil, let device = controller.device, device.isStarted, controller.isHeldByOtherTrail(device) {
            Section {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .accessibilityHidden(true)
                    Text("scenario.notice.other_trail \(device.name)").fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if !controller.isRunning, controller.url != nil, let device = controller.device,
           let fit = controller.deviceFit, fit == .off || fit == .noApp {
            let failure: PresentationError? = if case let .failed(error) = controller.powerOn { error } else { nil }
            Section {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: fit == .off && failure == nil ? "power" : "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Group {
                        if fit == .noApp {
                            Text("scenario.notice.no_app \(device.name)")
                        } else if let failure {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("scenario.notice.start_failed \(device.name)")
                                Text(failure.localizationKey).font(.callout).foregroundStyle(.secondary)
                            }
                        } else {
                            Text("scenario.notice.off \(device.name)")
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if fit == .off, device.canPowerOn { powerControl }
                }
            }
        }
    }

    /// Turn On, Starting… or Try Again in one place. The widest, hidden, holds the row's size.
    private var powerControl: some View {
        ZStack(alignment: .trailing) {
            Button("action.retry") {}.hidden().accessibilityHidden(true)
            switch controller.powerOn {
            case .idle:
                Button("scenario.turn_on", action: controller.startDevice)
            case .starting:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("device.display_state.starting").foregroundStyle(.secondary)
                }
            case .failed:
                Button("action.retry", action: controller.startDevice)
            }
        }
    }

    private var diagnostics: some View {
        Section {
            ForEach(Array(controller.diagnostics.enumerated()), id: \.offset) { _, problem in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(.red).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(ScenarioFailureWording.diagnostic(problem)).fixedSize(horizontal: false, vertical: true)
                        Text("scenario.place \(problem.line) \(problem.column)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .help(Text(verbatim: problem.message))
            }
        } header: {
            Text("scenario.errors \(controller.diagnostics.count)")
        } footer: {
            Text("scenario.errors.footer")
        }
    }

    // MARK: Values

    private var variables: some View {
        Section {
            ForEach(controller.variables, id: \.name) { variable in
                let value = Binding(
                    get: { controller.values[variable.name] ?? "" },
                    set: { controller.values[variable.name] = $0 }
                )
                let prompt = variable.defaultValue.map { Text(verbatim: $0) }
                    ?? (variable.required ? Text("scenario.variable.required") : Text("scenario.variable.default"))
                if variable.secret {
                    SecureField(text: value, prompt: prompt) {
                        // The lock after the name: every name starts at the same place.
                        HStack(spacing: 4) {
                            Text(verbatim: variable.name)
                            Image(systemName: "lock.fill").imageScale(.small).foregroundStyle(.secondary)
                                .accessibilityLabel(Text("scenario.variable.secret"))
                        }
                        .help(Text("scenario.variable.secret_help"))
                    }
                } else {
                    TextField(text: value, prompt: prompt) { Text(verbatim: variable.name) }
                }
            }
        } header: {
            Text("scenario.variables")
        } footer: {
            if controller.variables.contains(where: \.secret) { Text("scenario.variables.footer") }
        }
        .disabled(controller.isRunning)
    }

    private var values: ScenarioVariableValues {
        ScenarioVariableValues(variables: controller.variables) { [controller] in controller.value(of: $0) }
    }

    private var steps: some View {
        let steps = controller.steps
        return Section {
            ForEach(steps) { step in
                ScenarioStepRow(step: step, values: values, isExpanded: Binding(
                    get: { expanded.contains(step.id) },
                    set: { if $0 { expanded.insert(step.id) } else { expanded.remove(step.id) } }
                ))
                .id(step.id)
            }
        } header: {
            Text("scenario.steps \(steps.count)")
        }
    }
}
