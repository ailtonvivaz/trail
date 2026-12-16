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
                // Text sits on the bar: the rows end at its edge instead of fading behind it.
                .scrollEdgeEffectStyle(.hard, for: .bottom)
        }
        .frame(minWidth: 420, maxWidth: .infinity, minHeight: 440, maxHeight: .infinity)
        .onChange(of: controller.title, initial: true) { _, title in setTitle(title) }
        .onChange(of: controller.devicesKey) { controller.refreshDevices() }
        .onChange(of: failedStep) { _, step in if let step { expanded.insert(step) } }
        .errorAlert(error: controller.presentedError) { controller.presentedError = nil }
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
                            Text(verbatim: app).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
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
        if controller.otherRun != nil, let device = controller.device {
            Text("scenario.notice.busy \(device.name)")
        } else if controller.url == nil, let starter = controller.run?.startedBy {
            Text("scenario.notice.started_by \(starter.displayName)")
        } else if let error = controller.run?.error {
            Text(ScenarioFailureWording.run(error)).help(Text(verbatim: error.message))
        } else if !(controller.summary?.erasesDataFor ?? []).isEmpty {
            Text("scenario.notice.erases")
        }
    }

    /// The chosen device is off, or has not the app: said before running.
    @ViewBuilder
    private var deviceNotice: some View {
        if !controller.isRunning, controller.url != nil, let device = controller.device,
           let fit = controller.deviceFit, fit == .off || fit == .noApp {
            Section {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: fit == .off ? "power" : "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Group {
                        if fit == .off {
                            Text("scenario.notice.off \(device.name)")
                        } else {
                            Text("scenario.notice.no_app \(device.name)")
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if fit == .off, device.canPowerOn {
                        Button("scenario.turn_on", action: controller.startDevice)
                    }
                }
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
                    SecureField(text: value, prompt: prompt) { Text(verbatim: variable.name) }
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

    private var steps: some View {
        let steps = controller.steps
        return Section {
            ForEach(steps) { step in
                ScenarioStepRow(step: step, isExpanded: Binding(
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

extension TrailScenarioRun.Starter {
    /// Who started the Run, as presence names a client.
    var author: TrailClientAuthor {
        TrailClientAuthor(kind: clientKind, instanceID: "", name: clientName)
    }

    var displayName: String { author.displayName }

    var isAgent: Bool { clientKind == .cli || clientKind == .mcp }
}

/// Whether a list keeps the current step in view. The person's scroll wins; it comes back by itself a
/// little after they stop, as a song's lyrics do.
struct ListFollowing: Equatable {
    var isPaused = false
    /// The person's scroll ended: counts towards coming back.
    var isIdle = true

    static let returnDelay: Duration = .seconds(3)
}

/// Keeps `current` in view while the Scenario runs (`ListFollowing`).
struct FollowsCurrentStep: ViewModifier {
    let current: Int?
    let isRunning: Bool
    @Binding var following: ListFollowing
    let show: (Int) -> Void

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase in
                guard isRunning else { return }
                switch phase {
                case .tracking, .interacting: following = ListFollowing(isPaused: true, isIdle: false)
                case .idle: following.isIdle = true
                default: break
                }
            }
            .onChange(of: isRunning) { _, running in if running { following = ListFollowing() } }
            .onChange(of: current, initial: true) { _, step in
                guard !following.isPaused, let step else { return }
                withAnimation(.smooth(duration: 0.35)) { show(step) }
            }
            .task(id: following) {
                guard following.isPaused, following.isIdle else { return }
                do {
                    try await Task.sleep(for: ListFollowing.returnDelay)
                } catch {
                    return
                }
                following = ListFollowing()
            }
            .onChange(of: following.isPaused) { _, paused in
                guard !paused, let current else { return }
                withAnimation(.smooth(duration: 0.35)) { show(current) }
            }
    }
}
