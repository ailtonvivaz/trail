import SwiftUI
import TrailAppUI
import TrailClient
import TrailMirror

/// The Desktop's notices under the device's ladder (`DeviceSurfaceOverlay`): an app's biometric
/// prompt and failed operations, in the same `CanvasNotice`. It stays in the canvas while the
/// ladder covers it, so the biometric presentation and the prompt monitor keep running.
struct DesktopSurfaceNotice: View {
    @Bindable var workspace: DeviceWorkspaceController
    /// A notice of the device's ladder shows: this one shows nothing.
    let coveredByDevice: Bool
    @State private var biometricPresentation = BiometricOverlayPresentation()

    private enum Surface: Equatable {
        case biometric(DesktopBiometricPromptSnapshot, rejected: Bool)
        case applicationFailed(ApplicationLifecycleOperation, PresentationError)
        case screenshotFailed(PresentationError)
    }

    /// The most pressing surface: the mirror before what runs on it.
    private var surface: Surface? {
        if coveredByDevice { return nil }
        if let prompt = biometricPresentation.visiblePrompt {
            return .biometric(prompt, rejected: biometricPresentation.lastAttemptRejected)
        }
        // An install reports in its own notice (`ApplicationInstallFeedback`).
        if case let .failed(_, operation, error) = workspace.applications.lifecycleFeedback,
           operation != .install {
            return .applicationFailed(operation, error)
        }
        if case let .failed(error) = workspace.screenshotExportState { return .screenshotFailed(error) }
        return nil
    }

    var body: some View {
        ZStack {
            if let surface {
                CanvasNotice { content(surface) }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.snappy(duration: 0.2), value: surface)
        .onAppear(perform: synchronizeBiometrics)
        .onChange(of: workspace.biometrics.epoch) { _, epoch in
            biometricPresentation.beginEpoch(
                epoch,
                existingResponseCorrelationID: workspace.biometrics.lastResponse?.correlationID
            )
        }
        .onChange(of: cardPrompt) { _, prompt in
            biometricPresentation.observePrompt(prompt, epoch: workspace.biometrics.epoch)
        }
        .onChange(of: workspace.biometrics.lastResponse) { _, response in
            biometricPresentation.observeResponse(
                response,
                epoch: workspace.biometrics.epoch,
                reoffersAfterNonMatch: promptHiddenFromMirror
            )
        }
        .onDisappear { biometricPresentation.cancel() }
        // An app's biometric prompt must be answerable from any inspector tab, so the notice
        // holds the monitor while an app is selected. Detection reads the whole device. On
        // Android it is held whenever the device is ready too: Settings enrolling by hand needs
        // the sensor pill with or without an app.
        .task(id: PromptNoticeTarget(
            workspaceID: ObjectIdentifier(workspace),
            active: holdsPromptMonitor
        )) {
            guard holdsPromptMonitor else { return }
            await workspace.biometrics.hold(.promptNotice)
        }
    }

    private var holdsPromptMonitor: Bool {
        workspace.isReady
            && !workspace.toolAvailability.isUnsupported("biometrics")
            && (workspace.applications.selectedApplicationID != nil || workspace.device.platform == .android)
    }

    /// The prompt the glass card answers: an app asking, while an app is selected. Settings
    /// enrolling goes to the sensor pill (`DeviceStatusPill`).
    private var cardPrompt: DesktopBiometricPromptSnapshot? {
        guard let prompt = workspace.biometrics.prompt,
              prompt.asksToAuthenticate,
              workspace.applications.selectedApplicationID != nil
        else { return nil }
        return prompt
    }

    private struct PromptNoticeTarget: Hashable {
        let workspaceID: ObjectIdentifier
        let active: Bool
    }

    @ViewBuilder
    private func content(_ surface: Surface) -> some View {
        switch surface {
        case let .biometric(prompt, rejected):
            CanvasNoticeContent(
                systemImage: prompt.modality.systemImage,
                title: prompt.modality.title(on: workspace.device.platform),
                detail: biometricDetail(rejected: rejected)
            ) {
                // The answer side by side; Cancel, a way out rather than an answer, under it.
                VStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Button("biometrics.non_match") { workspace.biometrics.respond(.nonMatch) }
                            .disabled(!workspace.biometrics.canRespond(.nonMatch))
                        Button("biometrics.match") { workspace.biometrics.respond(.match) }
                            .buttonStyle(.glassProminent)
                            .disabled(!workspace.biometrics.canRespond(.match))
                    }
                    // The prompt mirrors black, so its own Cancel cannot be reached: Back dismisses it.
                    if promptHiddenFromMirror {
                        Button("action.cancel", action: workspace.back)
                            .buttonStyle(.borderless)
                            .disabled(!workspace.acceptsInput)
                    }
                }
            }
        case let .applicationFailed(operation, error):
            CanvasNoticeContent(
                systemImage: "trail.warning-fill",
                title: operation.failureTitle,
                detail: error.localizationKey
            ) {
                NoticeErrorDetails(error: error)
            } actions: {
                Button("action.close", action: workspace.applications.dismissLifecycleFeedback)
            }
        case let .screenshotFailed(error):
            CanvasNoticeContent(
                systemImage: "trail.warning-fill",
                title: "surface.screenshot_failed",
                detail: error.localizationKey
            ) {
                NoticeErrorDetails(error: error)
            } actions: {
                Button("action.close", action: workspace.dismissScreenshotExportFeedback)
            }
        }
    }

    private func biometricDetail(rejected: Bool) -> LocalizedStringResource {
        if rejected { return "surface.biometric.not_recognized" }
        let requester = workspace.applications.selectedApplication?.name ?? workspace.device.name
        return "surface.biometric.requested \(requester)"
    }

    /// Android's BiometricPrompt is a secure window: the mirror shows it black, so the notice is
    /// the only way to answer or leave it. The iOS sheet shows in the mirror with its own buttons.
    private var promptHiddenFromMirror: Bool {
        workspace.device.platform == .android && !workspace.device.isInstance
    }

    private func synchronizeBiometrics() {
        let epoch = workspace.biometrics.epoch
        biometricPresentation.beginEpoch(
            epoch,
            existingResponseCorrelationID: workspace.biometrics.lastResponse?.correlationID
        )
        biometricPresentation.observePrompt(cardPrompt, epoch: epoch)
    }
}

/// A live screen with something in passing, at the top of the device: a link opening.
struct DeviceStatusPill: View {
    @Bindable var workspace: DeviceWorkspaceController

    private enum Status: Hashable {
        case openingLink
        case enrollmentTouch
        case crash(String)
        case quickNav
    }

    private var status: Status? {
        guard workspace.watchStream == nil else { return nil }
        switch workspace.state {
        case .probing, .inputUnavailable:
            // Covered by the device's notice (`DeviceSurfaceOverlay`), as touch waits for input.
            return nil
        default:
            // A link may open in any app, so it reports here rather than in the app pill.
            if workspace.applications.activeOperation?.operation == .openURL { return .openingLink }
            if workspace.biometrics.prompt?.waitsForEnrollmentTouch == true,
               !workspace.biometrics.isEnrollingOnDevice { return .enrollmentTouch }
            if let crash = workspace.crashes.alert { return .crash(String(describing: crash.id)) }
            return workspace.screenReader.isQuickNavOn ? .quickNav : nil
        }
    }

    /// As the canvas's toast (`CanvasToastHost`), from the edge it sits at.
    var body: some View {
        ZStack {
            if let status {
                pill(status)
                    .id(status)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.35), value: status)
    }

    @ViewBuilder
    private func pill(_ status: Status) -> some View {
        switch status {
        case .openingLink:
            CanvasStatusPill {
                ProgressView().controlSize(.small)
                Text("app_pill.busy.open_url")
            }
        case .enrollmentTouch:
            EnrollmentSensorPill(biometrics: workspace.biometrics)
        case .crash:
            if let crash = workspace.crashes.alert {
                AppCrashPill(
                    crash: crash,
                    applicationName: workspace.applications.selectedApplication?.name ?? crash.processName,
                    crashes: workspace.crashes
                )
            }
        case .quickNav:
            ScreenReaderQuickNavPill(workspace: workspace)
        }
    }
}

/// Settings enrolling a fingerprint by hand waits for the sensor (the daemon reads it from the
/// biometric service, not the screen). The enrollment screens show in the mirror, so a pill at
/// the top rather than a card over their progress: the sensor's symbol and the action, with the
/// app pill's geometry (4 pt around a concentric capsule).
struct EnrollmentSensorPill: View {
    @Bindable var biometrics: BiometricsController

    private var touching: Bool { biometrics.isMutating }

    var body: some View {
        HStack(spacing: 6) {
            Image(symbol: "trail.fingerprint")
                .foregroundStyle(.pink)
                .padding(.leading, 10)
                .help(Text("biometrics.enroll_touch.help"))
                .accessibilityLabel(Text("biometrics.enroll_touch.help"))
            Button {
                biometrics.respond(.match)
            } label: {
                if touching {
                    ProgressView().controlSize(.small)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                } else {
                    Text("biometrics.enroll_touch")
                        .transition(.opacity)
                }
            }
            .buttonStyle(ControlPillButtonStyle(wide: true))
            .foregroundStyle(.tint)
            .disabled(touching || !biometrics.canRespond(.match))
        }
        .font(.callout)
        .lineLimit(1)
        .padding(4)
        .fixedSize()
        .clipShape(.capsule)
        .glassEffect(
            .regular.tint(Color(nsColor: .windowBackgroundColor).opacity(0.5)),
            in: .capsule
        )
        .animation(.snappy(duration: 0.25), value: touching)
    }
}

private extension ApplicationLifecycleOperation {
    var failureTitle: LocalizedStringResource {
        switch self {
        case .select: "surface.app_failed.select"
        case .install: "application.install.failed"
        case .uninstall: "surface.app_failed.uninstall"
        case .launch, .activate: "surface.app_failed.open"
        case .relaunch: "surface.app_failed.relaunch"
        case .terminate: "surface.app_failed.terminate"
        case .reset, .clearData: "surface.app_failed.reset"
        case .openURL: "surface.app_failed.open_url"
        }
    }
}

/// The device-off notice's one services switch: everything off or everything on, chosen before the
/// boot, which is when it saves the most. One service at a time is the Info inspector's, the CLI's
/// and the agent's.
struct SystemServicesPowerSwitch: View {
    let controller: SimulatorServicesController
    let deviceID: String

    var body: some View {
        // A macOS switch keeps its label beside it at its own width; the row lays out label and
        // switch itself to span the notice.
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("services.power_switch")
                Text("services.power_switch.saving")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            Toggle("services.power_switch", isOn: Binding(
                get: { controller.everythingOff },
                set: { controller.setAll(on: !$0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .disabled(controller.catalog == nil || controller.isChanging)
        }
        .accessibilityIdentifier("surface.services_switch")
        .task(id: deviceID) {
            // Follows the device's state for the switch, keeping the app the Info follows.
            await controller.follow(applicationID: controller.applicationID)
        }
    }
}

/// The selected app crashed. The device keeps working (it is back on its Home screen), so the
/// pill never blocks the mirror: it says what happened and offers the crash. It has one state —
/// the crash is known at once; only the crash page waits for the system report.
struct AppCrashPill: View {
    let crash: CrashSummary
    let applicationName: String
    let crashes: CrashesController

    var body: some View {
        CanvasStatusPill {
            Image(symbol: "trail.crashes")
                .symbolRenderingMode(.multicolor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("crash_pill.title \(applicationName)")
                    .fontWeight(.medium)
                if let headline = crash.headline {
                    Text(verbatim: headline)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: 260, alignment: .leading)
            HStack(spacing: 8) {
                Button("crash_pill.view") { crashes.reveal(crash.id) }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                Button("crash_pill.dismiss", systemImage: "xmark") { crashes.dismissAlert() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            .fixedSize()
        }
    }
}
