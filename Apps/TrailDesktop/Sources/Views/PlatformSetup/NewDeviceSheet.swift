import SwiftUI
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
    @State private var name: String
    @State private var model: String
    @State private var systemID: String
    @State private var nameEdited = false
    @State private var showsLicense = false

    init(controller: PlatformSetupController, platform: DevicePlatform) {
        self.controller = controller
        self.platform = platform
        let catalog = controller.entry(for: platform)?.catalog
        let firstModel = catalog?.models.first
        let systems = catalog?.systems ?? []
        let firstSystem = systems.first { $0.installed && $0.unsupportedReason == nil }
            ?? systems.first { $0.unsupportedReason == nil }
            ?? systems.first
        _model = State(initialValue: firstModel?.id ?? "")
        _name = State(initialValue: firstModel?.name ?? "")
        _systemID = State(initialValue: firstSystem?.version ?? "")
    }

    private var entry: TrailPlatformSetupEntry? { controller.entry(for: platform) }
    private var models: [TrailPlatformSetupModel] { entry?.catalog?.models ?? [] }
    private var systems: [TrailPlatformSetupSystem] { entry?.catalog?.systems ?? [] }
    private var selectedSystem: TrailPlatformSetupSystem? { systems.first { $0.version == systemID } }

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
        return !model.isEmpty && system.unsupportedReason == nil
            && !name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField(
                        "new_device.field.name",
                        text: Binding(get: { name }, set: { name = $0; nameEdited = true })
                    )
                    Picker(modelTitle, selection: $model) {
                        ForEach(models, id: \.id) { Text(verbatim: $0.name).tag($0.id) }
                    }
                    Picker(systemTitle, selection: $systemID) {
                        ForEach(systems, id: \.version) { system in
                            Text(systemLabel(system))
                                .tag(system.version)
                                .disabled(system.unsupportedReason != nil)
                        }
                    }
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
        .onChange(of: model) { _, new in
            if !nameEdited, let item = models.first(where: { $0.id == new }) { name = item.name }
        }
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
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        switch platform {
        case .ios:
            controller.addDevice(
                platform: platform, model: model, build: system.build, systemVersion: system.version,
                name: trimmed, acceptedLicenses: licenses
            )
        case .android:
            controller.addDevice(
                platform: platform, model: model, systemVersion: system.build ?? system.version,
                name: trimmed, acceptedLicenses: licenses
            )
        }
        dismiss()
    }
}
