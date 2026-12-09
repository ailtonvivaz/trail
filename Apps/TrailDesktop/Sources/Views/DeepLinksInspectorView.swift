import AppKit
import SwiftUI

struct DeepLinksInspectorStrings: Sendable {
    let title: LocalizedStringResource = "deep_links.title"
    let loading: LocalizedStringResource = "deep_links.loading"
    let requiresDevice: LocalizedStringResource = "deep_links.requires_device"
    let requiresDeviceDescription: LocalizedStringResource =
        "deep_links.requires_device_description"
    let requiresApplication: LocalizedStringResource = "deep_links.requires_application"
    let requiresApplicationDescription: LocalizedStringResource =
        "deep_links.requires_application_description"
    let unavailable: LocalizedStringResource = "deep_links.unavailable"
    let failed: LocalizedStringResource = "deep_links.failed"
    let stale: LocalizedStringResource = "deep_links.stale"
    let cancelled: LocalizedStringResource = "deep_links.cancelled"
    let dismiss: LocalizedStringResource = "action.dismiss"
    let errorTitle: LocalizedStringResource = "deep_links.error.title"
    let executionSection: LocalizedStringResource = "deep_links.execution.title"
    let url: LocalizedStringResource = "deep_links.url"
    let urlPlaceholder: LocalizedStringResource = "deep_links.url.placeholder"
    let name: LocalizedStringResource = "deep_links.name"
    let open: LocalizedStringResource = "deep_links.open"
    let save: LocalizedStringResource = "deep_links.save"
    let savedSection: LocalizedStringResource = "deep_links.saved.title"
    let savedEmpty: LocalizedStringResource = "deep_links.saved.empty"
    let savedEmptyDescription: LocalizedStringResource =
        "deep_links.saved.empty_description"
    let listUnavailable: LocalizedStringResource = "deep_links.saved.unavailable"
    let listFailed: LocalizedStringResource = "deep_links.saved.failed"
    let selectLink: LocalizedStringResource = "deep_links.saved.select"
    let openApplications: LocalizedStringResource = "deep_links.open_applications"
    let delete: LocalizedStringResource = "deep_links.delete"
    let capabilityDegraded: LocalizedStringResource = "deep_links.capability.degraded"
    let actionCancelled: LocalizedStringResource = "deep_links.action.cancelled"
    let actionStale: LocalizedStringResource = "deep_links.action.stale"
    let optional: LocalizedStringResource = "deep_links.name.optional"
    let savedFooter: LocalizedStringResource = "deep_links.saved.footer"
    let openInApp: LocalizedStringResource = "deep_links.open_in_app"
    let copyURL: LocalizedStringResource = "deep_links.copy_url"
}

struct DeepLinksInspectorView: View {
    let controller: DeepLinksController
    let deviceID: String?
    let applicationID: String?
    var strings = DeepLinksInspectorStrings()
    var showApplications: (() -> Void)?

    @State private var urlText = ""
    @State private var nameText = ""

    var body: some View {
        primaryContent
        .task(id: targetIdentity) {
            controller.setTarget(deviceID: deviceID, applicationID: applicationID)
        }
        .onDisappear {
            controller.deactivate()
        }
        .errorAlert(
            strings.errorTitle,
            error: controller.presentedError,
            dismissTitle: strings.dismiss,
            onDismiss: controller.dismissError
        )
    }

    private var targetIdentity: DeepLinksViewTargetIdentity {
        DeepLinksViewTargetIdentity(deviceID: deviceID, applicationID: applicationID)
    }

    @ViewBuilder
    private var primaryContent: some View {
        switch controller.presentationState {
        case .inactive, .loading:
            unavailable(
                title: strings.loading,
                description: nil,
                systemImage: "link",
                showsProgress: true
            )
        case .requiresDevice:
            unavailable(
                title: strings.requiresDevice,
                description: strings.requiresDeviceDescription,
                systemImage: "rectangle.on.rectangle.slash"
            )
        case .requiresApplication:
            ContentUnavailableView {
                Label {
                    Text(strings.requiresApplication)
                } icon: {
                    Image(systemName: "app.dashed")
                }
            } description: {
                Text(strings.requiresApplicationDescription)
            } actions: {
                if let showApplications {
                    Button(strings.openApplications) {
                        showApplications()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .unavailable(error):
            errorContent(title: strings.unavailable, error: error, systemImage: "nosign")
        case let .stale(error):
            errorContent(title: strings.stale, error: error, systemImage: "clock.arrow.circlepath")
        case .cancelled:
            unavailable(
                title: strings.cancelled,
                description: nil,
                systemImage: "xmark.circle"
            )
        case let .failed(error):
            errorContent(
                title: strings.failed,
                error: error,
                systemImage: "exclamationmark.triangle"
            )
        case .ready:
            editor
        }
    }

    /// Open or save on top, the app's saved links below; a saved link opens with one click.
    private var editor: some View {
        Form {
            Section {
                TextField(text: $urlText, prompt: Text(strings.urlPlaceholder)) {
                    Text(strings.url)
                }
                .monospaced()
                .autocorrectionDisabled()
                .onSubmit { controller.open(urlText: urlText) }

                TextField(text: $nameText, prompt: Text(strings.optional)) {
                    Text(strings.name)
                }

                HStack {
                    if case .running = controller.actionState {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                    Button {
                        controller.save(urlText: urlText, nameText: nameText)
                        urlText = ""
                        nameText = ""
                    } label: {
                        Label { Text(strings.save) } icon: { Image(systemName: "plus") }
                    }
                    .disabled(!controller.canSave(urlText: urlText, nameText: nameText))

                    Button {
                        controller.open(urlText: urlText)
                    } label: {
                        Label { Text(strings.open) } icon: { Image(systemName: "arrow.up.forward.app") }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!controller.canOpen(urlText: urlText))
                }
            } header: {
                Text(strings.executionSection)
            } footer: {
                actionNotice
            }

            Section {
                libraryContent
            } header: {
                HStack {
                    Text(strings.savedSection)
                    Spacer()
                    if controller.isBusy {
                        ProgressView().controlSize(.mini)
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(strings.savedFooter)
                    capabilityNotice
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var libraryContent: some View {
        switch controller.libraryState {
        case .idle, .loading:
            LabeledContent {
                ProgressView().controlSize(.small)
            } label: {
                Text(strings.loading).foregroundStyle(.secondary)
            }
        case .empty:
            ContentUnavailableView {
                Label { Text(strings.savedEmpty) } icon: { Image(systemName: "link") }
            } description: {
                Text(strings.savedEmptyDescription)
            }
        case .ready:
            ForEach(controller.links) { link in
                DeepLinkRow(
                    link: link,
                    strings: strings,
                    canOpen: !controller.isBusy && controller.capability?.openURL.status != .unavailable,
                    canDelete: !controller.isBusy && controller.capability?.delete.status != .unavailable,
                    open: { controller.open(urlText: link.url.absoluteString) },
                    delete: {
                        controller.select(link.id)
                        controller.deleteSelected()
                    }
                )
            }
        case let .unavailable(error):
            inlineError(title: strings.listUnavailable, error: error, systemImage: "nosign")
        case let .stale(error):
            inlineError(title: strings.stale, error: error, systemImage: "clock.arrow.circlepath")
        case .cancelled:
            Label { Text(strings.cancelled) } icon: { Image(systemName: "xmark.circle") }
                .foregroundStyle(.secondary)
        case let .failed(error):
            inlineError(title: strings.listFailed, error: error, systemImage: "exclamationmark.triangle")
        }
    }

    private var selectedLinkBinding: Binding<String?> {
        Binding(
            get: { controller.selectedLinkID },
            set: { controller.select($0) }
        )
    }

    @ViewBuilder
    private var capabilityNotice: some View {
        if controller.capability?.isDegraded == true {
            Label {
                Text(strings.capabilityDegraded)
            } icon: {
                Image(systemName: "exclamationmark.circle")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var actionNotice: some View {
        switch controller.actionState {
        case .running:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(Text(strings.loading))
        case .cancelled:
            Label {
                Text(strings.actionCancelled)
            } icon: {
                Image(systemName: "xmark.circle")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        case .stale:
            Label {
                Text(strings.actionStale)
            } icon: {
                Image(systemName: "clock.arrow.circlepath")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        case .idle, .succeeded, .failed:
            EmptyView()
        }
    }

    private func errorContent(
        title: LocalizedStringResource,
        error: PresentationError,
        systemImage: String
    ) -> some View {
        unavailable(
            title: title,
            description: error.localizationKey,
            systemImage: systemImage
        )
    }

    private func inlineError(
        title: LocalizedStringResource,
        error: PresentationError,
        systemImage: String
    ) -> some View {
        ContentUnavailableView {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
            }
        } description: {
            Text(error.localizationKey)
        }
    }

    private func unavailable(
        title: LocalizedStringResource,
        description: LocalizedStringResource?,
        systemImage: String,
        showsProgress: Bool = false
    ) -> some View {
        ContentUnavailableView {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
            }
        } description: {
            if let description {
                Text(description)
            }
        } actions: {
            if showsProgress {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DeepLinksViewTargetIdentity: Hashable {
    let deviceID: String?
    let applicationID: String?
}

private struct DeepLinkRow: View {
    let link: DesktopSavedDeepLink
    let strings: DeepLinksInspectorStrings
    let canOpen: Bool
    let canDelete: Bool
    let open: () -> Void
    let delete: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                let url = link.url.absoluteString
                if link.name != url {
                    Text(verbatim: link.name).lineLimit(1)
                }
                Text(verbatim: url)
                    .monospaced()
                    .font(.caption)
                    .foregroundStyle(link.name != url ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button(action: open) {
                Label { Text(strings.open) } icon: { Image(systemName: "arrow.up.forward.app") }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(strings.openInApp)
            .disabled(!canOpen)
        }
        .contextMenu {
            Button(action: open) {
                Label { Text(strings.openInApp) } icon: { Image(systemName: "arrow.up.forward.app") }
            }
            .disabled(!canOpen)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link.url.absoluteString, forType: .string)
            } label: {
                Label { Text(strings.copyURL) } icon: { Image(systemName: "doc.on.doc") }
            }
            Divider()
            Button(role: .destructive, action: delete) {
                Label { Text(strings.delete) } icon: { Image(systemName: "trash") }
            }
            .disabled(!canDelete)
        }
    }
}
