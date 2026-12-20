import SwiftUI
import TrailAppUI
import TrailClient

/// Which platform the sidebar `+` menu's "New …" sheet creates a device for.
struct NewDeviceRequest: Identifiable, Equatable {
    let platform: DevicePlatform
    var id: DevicePlatform { platform }
}

/// Sidebar `+` › New iPhone Simulator… / New Android Emulator…: one compact form sheet fed by the
/// daemon's catalog. A system that is not installed downloads first; confirming closes the sheet and
/// the platform's setup row in the sidebar shows the job. The click is the consent.
struct NewDeviceSheet: View {
    let controller: PlatformSetupController
    let platform: DevicePlatform

    @Environment(\.dismiss) private var dismiss
    @State private var form: NewDeviceForm
    @State private var showsLicense = false

    init(controller: PlatformSetupController, platform: DevicePlatform) {
        self.controller = controller
        self.platform = platform
        _form = State(initialValue: NewDeviceForm(catalog: controller.entry(for: platform)?.catalog))
    }

    private var entry: TrailPlatformSetupEntry? { controller.entry(for: platform) }
    private var systems: [TrailPlatformSetupSystem] { form.catalog.systems }
    private var selectedSystem: TrailPlatformSetupSystem? { form.selectedSystem }

    /// The selected system needs a download first.
    private var needsDownload: Bool {
        guard let system = selectedSystem else { return false }
        return !system.installed && system.unsupportedReason == nil
    }

    private var pendingLicenseIDs: [String] {
        (entry?.licenses ?? []).filter { !$0.accepted }.map(\.id)
    }

    private var canCreate: Bool {
        guard let system = selectedSystem else { return false }
        return !form.model.isEmpty && system.unsupportedReason == nil
            && !form.name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Picker(systemTitle, selection: Binding(get: { form.systemID }, set: { form.selectSystem($0) })) {
                        ForEach(systems, id: \.version) { system in
                            Text(systemLabel(system))
                                .tag(system.version)
                                .disabled(system.unsupportedReason != nil)
                        }
                    }
                    Picker(modelTitle, selection: Binding(get: { form.model }, set: { form.selectModel($0) })) {
                        ForEach(form.models, id: \.id) { Text(verbatim: $0.name).tag($0.id) }
                    }
                    TextField(
                        "new_device.field.name",
                        text: Binding(get: { form.name }, set: { form.writeName($0) })
                    )
                } header: {
                    Text(sheetTitle)
                } footer: {
                    footer
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("new_device.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if needsDownload {
                    Button("new_device.download_and_create") { confirm() }.disabled(!canCreate)
                } else {
                    Button("new_device.create") { confirm() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canCreate)
                }
            }
            .controlSize(.large)
            .padding(20)
        }
        .frame(width: 460)
        .onChange(of: entry?.catalog) { _, catalog in form.update(catalog: catalog) }
        .sheet(isPresented: $showsLicense) {
            PlatformLicenseSheet(controller: controller, platform: platform, licenseIDs: pendingLicenseIDs)
        }
    }

    // MARK: Text

    private var sheetTitle: LocalizedStringResource {
        switch platform {
        case .ios: "new_device.title.ios"
        case .android: "new_device.title.android"
        }
    }

    private var modelTitle: LocalizedStringResource {
        switch platform {
        case .ios: "new_device.field.model.ios"
        case .android: "new_device.field.model.android"
        }
    }

    private var systemTitle: LocalizedStringResource {
        switch platform {
        case .ios: "new_device.field.system.ios"
        case .android: "new_device.field.system.android"
        }
    }

    private func systemLabel(_ system: TrailPlatformSetupSystem) -> LocalizedStringResource {
        let version = system.version
        if let reason = system.unsupportedReason {
            let why = String(localized: unsupportedText(reason))
            switch platform {
            case .ios: return "new_device.system.ios.blocked \(version) \(why)"
            case .android: return "new_device.system.android.blocked \(version) \(system.build ?? version) \(why)"
            }
        }
        if !system.installed, let bytes = system.downloadBytes {
            let size = Self.bytes(bytes)
            switch platform {
            case .ios: return "new_device.system.ios.download \(version) \(size)"
            case .android: return "new_device.system.android.download \(version) \(system.build ?? version) \(size)"
            }
        }
        switch platform {
        case .ios: return "new_device.system.ios \(version)"
        case .android: return "new_device.system.android \(version) \(system.build ?? version)"
        }
    }

    private func unsupportedText(_ reason: TrailPlatformSetupReason) -> LocalizedStringResource {
        switch reason {
        case .xcodeUnsupported, .xcodeNotInstalled, .xcodeNeedsFirstLaunch: "new_device.unsupported.xcode"
        case .toolsMissing, .toolsOutdated: "new_device.unsupported.tools"
        default: "new_device.unsupported.other"
        }
    }

    @ViewBuilder private var footer: some View {
        if needsDownload, let system = selectedSystem {
            VStack(alignment: .leading, spacing: 4) {
                Text(downloadSentence(system))
                if platform == .android, !pendingLicenseIDs.isEmpty {
                    HStack(spacing: 4) {
                        Text("new_device.license")
                        Button("platform_setup.license.read") { showsLicense = true }.buttonStyle(.link)
                    }
                }
            }
        }
    }

    private func downloadSentence(_ system: TrailPlatformSetupSystem) -> LocalizedStringResource {
        let version = system.version
        let free = Self.bytes(controller.snapshot?.disk.freeBytes ?? 0)
        switch (platform, system.downloadBytes) {
        case let (.ios, bytes?): return "new_device.footer.ios \(version) \(Self.bytes(bytes)) \(free)"
        case (.ios, nil): return "new_device.footer.ios.unknown \(version) \(free)"
        case let (.android, bytes?): return "new_device.footer.android \(version) \(Self.bytes(bytes)) \(free)"
        case (.android, nil): return "new_device.footer.android.unknown \(version) \(free)"
        }
    }

    private static func bytes(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .file))
    }

    // MARK: Action

    /// Closes the sheet; the platform's setup row walks the job (download first only when needed).
    /// iOS picks the system by runtime build and version; Android by API level (the catalog's build).
    private func confirm() {
        guard canCreate, let system = selectedSystem else { return }
        let licenses = needsDownload ? pendingLicenseIDs : []
        let trimmed = form.name.trimmingCharacters(in: .whitespaces)
        switch platform {
        case .ios:
            controller.addDevice(
                platform: platform, model: form.model, build: system.build, systemVersion: system.version,
                name: trimmed, acceptedLicenses: licenses
            )
        case .android:
            controller.addDevice(
                platform: platform, model: form.model, systemVersion: system.build ?? system.version,
                name: trimmed, acceptedLicenses: licenses
            )
        }
        dismiss()
    }
}
