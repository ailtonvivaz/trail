import AppKit
import SwiftUI

struct PermissionsInspectorView: View {
    @Bindable var controller: PermissionsController
    @Bindable var biometricsController: BiometricsController
    /// False when the device reports no biometrics channel (physical_unsupported).
    var showsBiometrics = true
    let applicationID: String?
    let platform: DesktopDevicePlatform
    var showApplications: (() -> Void)?

    var body: some View {
        content
        .task(id: applicationID) {
            controller.setTarget(applicationID: applicationID)
        }
        .onDisappear {
            controller.deactivate()
        }
        .confirmationDialog(
            confirmationTitle,
            isPresented: confirmationBinding,
            titleVisibility: .visible
        ) {
            Button(confirmationActionTitle, role: .destructive) {
                controller.confirmPendingIntent()
            }
            Button("action.cancel", role: .cancel) {
                controller.cancelPendingIntent()
            }
        } message: {
            Text(confirmationMessage)
        }
        .errorAlert(error: controller.presentedError) { controller.presentedError = nil }
    }

    /// System Settings › Privacy, for one app: the Face ID enrollment, then each protected use
    /// with its status. Answering a Face ID prompt happens on the mirror overlay, not here.
    private var content: some View {
        Form {
            if showsBiometrics { biometricsSection }

            if let reconciliationError = controller.reconciliationError {
                Section {
                    LabeledContent {
                        Button("action.dismiss") {
                            controller.dismissReconciliationError()
                        }
                    } label: {
                        Label {
                            Text(reconciliationError.localizationKey)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle")
                        }
                        .foregroundStyle(.orange)
                    }
                }
            }

            Section {
                permissionsContent
            } header: {
                // The app is already named by the app picker; the tab is "Permissions". The section is what
                // Settings calls this same list.
                HStack {
                    Text("permissions.section_title")
                        .lineLimit(1)
                    Spacer()
                    if controller.isRefreshing || controller.isMutating || biometricsController.isMutating {
                        ProgressView().controlSize(.mini)
                    } else if controller.lastReceipt != nil {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityLabel(Text("permissions.change_confirmed"))
                    }
                    if controller.presentationState == .ready {
                        // No refresh: the list follows the device on its own (permissions topic).
                        // As Apps › Install: a Form section header grays everything in it, the button too.
                        Button("permissions.reset_all") {
                            controller.requestReset()
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.tint)
                        .controlSize(.small)
                        .disabled(!controller.canReset || controller.isRefreshing)
                    }
                }
            } footer: {
                capabilityNotes
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var permissionsContent: some View {
        Group {
            switch controller.presentationState {
            case .inactive:
                ContentUnavailableView {
                    Label("permissions.inactive", systemImage: "hand.raised")
                }
            case .requiresApplication:
                ContentUnavailableView {
                    Label("permissions.requires_application", systemImage: "app.dashed")
                } description: {
                    Text("permissions.requires_application_description")
                } actions: {
                    if let showApplications {
                        Button("permissions.open_applications", action: showApplications)
                    }
                }
            case .loading:
                ContentUnavailableView {
                    Label("permissions.loading", systemImage: "hand.raised")
                } actions: {
                    ProgressView()
                        .controlSize(.small)
                }
            case let .unavailable(error):
                ContentUnavailableView {
                    Label("capability.unavailable", systemImage: "nosign")
                } description: {
                    Text(error.localizationKey)
                }
            case .empty:
                ContentUnavailableView {
                    Label("permissions.empty", systemImage: "hand.raised")
                } description: {
                    Text("permissions.empty_description")
                }
            case let .failed(error):
                ContentUnavailableView {
                    Label("permissions.failed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error.localizationKey)
                }
            case .ready:
                if let catalog = controller.catalog {
                    ForEach(catalog.rows) { row in
                        PermissionRowView(
                            row: row,
                            setAvailability: controller.capability?.set,
                            isMutating: controller.isMutating,
                            isThisRowMutating: controller.mutatingRowID == row.id,
                            requestStatusChange: { status in
                                controller.requestStatusChange(rowID: row.id, to: status)
                            }
                        )
                    }
                } else {
                    ContentUnavailableView {
                        Label("permissions.loading", systemImage: "hand.raised")
                    } actions: {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
        }
    }

    /// The device's sensor once read; generic Biometrics until then or when unknown.
    private var sensor: DesktopBiometricModality {
        biometricsController.enrollment?.sensor ?? .unknown
    }

    private var biometricsSection: some View {
        Section {
            biometricsContent
        } header: {
            Label {
                Text(sensor.title(on: platform))
            } icon: {
                Image(systemName: sensor.systemImage)
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if sensor == .unknown {
                    Text("biometrics.prompt_footer")
                } else {
                    Text("biometrics.prompt_footer.named \(Text(sensor.title(on: platform)))")
                }
                biometricsCapabilityNotes
            }
        }
    }

    @ViewBuilder
    private var biometricsContent: some View {
        switch biometricsController.presentationState {
        case .inactive:
            ContentUnavailableView {
                Label("biometrics.inactive", systemImage: sensor.systemImage)
            }
        case .loading:
            ContentUnavailableView {
                Label("biometrics.loading", systemImage: sensor.systemImage)
            } actions: {
                ProgressView()
                    .controlSize(.small)
            }
        case let .unavailable(error):
            ContentUnavailableView {
                Label("biometrics.unavailable", systemImage: "nosign")
            } description: {
                VStack(spacing: 4) {
                    Text(error.localizationKey)
                    Text(verbatim: error.technicalCode)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
        case let .failed(error):
            ContentUnavailableView {
                Label("biometrics.failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error.localizationKey)
            }
        case .ready:
            biometricReadyContent
        }
    }

    @ViewBuilder
    private var biometricReadyContent: some View {
        if let error = biometricsController.presentedError {
            LabeledContent {
                Button("action.dismiss") {
                    biometricsController.presentedError = nil
                }
            } label: {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(error.localizationKey)
                        Text(verbatim: error.technicalCode)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                } icon: {
                    Image(systemName: "exclamationmark.triangle")
                }
            }
        }

        if let enrollment = biometricsController.enrollment,
           biometricsController.capability?.setEnrollment.isUsable == true
        {
            PendingToggle(
                isOn: enrollment.enrolled,
                pending: pendingEnrollment,
                set: { biometricsController.requestEnrollment($0) }
            ) {
                Text(sensor.enrolledTitle(on: platform))
            }
            .disabled(!biometricsController.canSetEnrollment)
            .confirmationDialog(
                "biometrics.enroll_confirmation.title",
                isPresented: enrollmentConfirmationPresented,
                titleVisibility: .visible
            ) {
                Button("biometrics.enroll_confirmation.action", action: biometricsController.confirmEnrollment)
                Button("action.cancel", role: .cancel, action: biometricsController.cancelEnrollmentConfirmation)
            } message: {
                Text("biometrics.enroll_confirmation.message")
            }
        } else {
            LabeledContent("biometrics.enrollment") {
                Text(biometricEnrollmentStatus).foregroundStyle(.secondary)
            }
        }
    }

    private var enrollmentConfirmationPresented: Binding<Bool> {
        Binding(
            get: { biometricsController.enrollmentConfirmationRequested },
            set: { isPresented in
                if !isPresented { biometricsController.cancelEnrollmentConfirmation() }
            }
        )
    }

    /// Where the enrollment switch is headed while the device applies it.
    private var pendingEnrollment: Bool? {
        if case let .enrollment(enrolled) = biometricsController.mutation { return enrolled }
        return nil
    }

    private var biometricEnrollmentStatus: LocalizedStringResource {
        guard let enrollment = biometricsController.enrollment else {
            return biometricsController.capability?.getEnrollment.isUsable == true
                ? "biometrics.enrollment_unknown"
                : "biometrics.enrollment_unavailable"
        }
        return enrollment.enrolled ? "biometrics.enrolled" : "biometrics.not_enrolled"
    }

    @ViewBuilder
    private var biometricsCapabilityNotes: some View {
        VStack(alignment: .leading, spacing: 4) {
            if biometricsController.capability?.detectPrompt.status == .degraded {
                capabilityNote("biometrics.prompt_degraded")
            }
            if biometricsController.capability?.getEnrollment.status == .degraded {
                capabilityNote("biometrics.enrollment_degraded")
            }
            if biometricsController.capability?.setEnrollment.status == .degraded {
                capabilityNote("biometrics.set_enrollment_degraded")
            } else if biometricsController.capability?.setEnrollment.status == .unavailable {
                capabilityNote("biometrics.set_enrollment_unavailable")
            }
        }
    }

    @ViewBuilder
    private var capabilityNotes: some View {
        VStack(alignment: .leading, spacing: 4) {
            if controller.capability?.list.status == .degraded {
                capabilityNote("permissions.list_degraded")
            }
            if controller.capability?.set.status == .degraded {
                capabilityNote("permissions.set_degraded")
            } else if controller.capability?.set.status == .unavailable {
                capabilityNote("permissions.set_unavailable")
            }
            if controller.capability?.reset.status == .degraded {
                capabilityNote("permissions.reset_degraded")
            } else if controller.capability?.reset.status == .unavailable {
                capabilityNote("permissions.reset_unavailable")
            }
        }
    }

    private func capabilityNote(_ resource: LocalizedStringResource) -> some View {
        Label {
            Text(resource)
        } icon: {
            Image(systemName: "info.circle")
        }
        .foregroundStyle(.secondary)
    }

    private var confirmationBinding: Binding<Bool> {
        Binding(
            get: { controller.pendingConfirmation != nil },
            set: { if !$0 { controller.cancelPendingIntent() } }
        )
    }

    private var confirmationTitle: LocalizedStringResource {
        switch controller.pendingConfirmation {
        case .set: "permissions.confirm_change_title"
        case .reset: "permissions.confirm_reset_title"
        case nil: "permissions.confirm_change_title"
        }
    }

    private var confirmationActionTitle: LocalizedStringResource {
        switch controller.pendingConfirmation {
        case .set: "permissions.confirm_change"
        case .reset: "permissions.confirm_reset"
        case nil: "permissions.confirm_change"
        }
    }

    private var confirmationMessage: LocalizedStringResource {
        switch controller.pendingConfirmation?.impact {
        case .appRestart: "permissions.impact.app_restart"
        case .springboardRestart: "permissions.impact.springboard_restart"
        case .some(.none), nil: "permissions.impact.none"
        }
    }
}

private struct PermissionRowView: View {
    let row: DesktopPermissionRow
    let setAvailability: DesktopPermissionsOperationAvailability?
    let isMutating: Bool
    let isThisRowMutating: Bool
    let requestStatusChange: (DesktopPermissionStatus) -> Void

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                if isThisRowMutating {
                    ProgressView().controlSize(.small)
                }
                statusControl
            }
        } label: {
            Label {
                Text(row.kind.title)
            } icon: {
                Image(systemName: row.kind.symbolName)
            }
        }
        .help(Text(verbatim: row.nativeIdentifiers.joined(separator: "\n")))
        .contextMenu {
            if !row.nativeIdentifiers.isEmpty {
                Button("permissions.copy_identifier", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.nativeIdentifiers.joined(separator: "\n"), forType: .string)
                }
            }
        }
        .disabled(isMutating && !isThisRowMutating)
    }

    @ViewBuilder
    private var statusControl: some View {
        if row.isConfigurable, setAvailability?.isUsable == true {
            Picker(
                selection: Binding(
                    get: { row.status },
                    set: { status in
                        requestStatusChange(status)
                    }
                )
            ) {
                if !row.settableStatuses.contains(row.status) {
                    Text(row.status.title)
                        .tag(row.status)
                        .disabled(true)
                }
                ForEach(row.settableStatuses, id: \.self) { status in
                    Text(status.title)
                        .tag(status)
                }
            } label: {
                Text("permissions.status")
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .disabled(isMutating)
        } else {
            Text(row.status.title)
                .foregroundStyle(.secondary)
        }
    }
}
