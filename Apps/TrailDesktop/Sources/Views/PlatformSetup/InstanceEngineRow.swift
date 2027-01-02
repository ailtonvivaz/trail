import SwiftUI
import TrailClient
import TrailMirror

/// Settings › Platforms: the engine that opens app instances of a platform, with its installation.
struct InstanceEngineRow: View {
    let controller: PlatformSetupController
    let platform: DevicePlatform
    @State private var request: InstanceEngineContent.Action?

    var body: some View {
        if let engine = controller.engine(for: platform) {
            let content = InstanceEngineContent(engine)
            SettingsRow(title: "instance_engine.title", subtitle: content.detail) {
                Image(symbol: content.symbol).foregroundStyle(content.tint)
            } trailing: {
                if content.working {
                    HStack {
                        ProgressView().controlSize(.small)
                        if content.cancellable {
                            Button("action.cancel") { controller.cancelEngine(platform) }
                        }
                    }
                } else if let action = content.action, let title = content.actionTitle {
                    Button(title) { request = action }
                }
            }
            .instanceEngineRequest($request, engine: engine, controller: controller)
            if let notice = controller.engineNotices[platform] {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// "This Mac": app instances, the way to run an app without a simulator, an emulator or a device. One
/// row per platform; either one is enough to continue.
struct OnboardingInstancesCard: View {
    let setup: PlatformSetupController

    private var platforms: [DevicePlatform] { DevicePlatform.allCases.filter { setup.engine(for: $0) != nil } }

    var body: some View {
        if !platforms.isEmpty {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(platforms, id: \.self) { platform in
                        if platform != platforms.first { Divider() }
                        OnboardingInstanceRow(setup: setup, platform: platform)
                    }
                }
                .padding(4)
            }
        }
    }
}

private struct OnboardingInstanceRow: View {
    let setup: PlatformSetupController
    let platform: DevicePlatform
    @State private var request: InstanceEngineContent.Action?

    var body: some View {
        if let engine = setup.engine(for: platform) {
            let content = InstanceEngineContent(engine)
            PlatformSetupRow(
                controller: setup, platform: platform,
                title: platform == .ios ? "instance_engine.title.ios" : "instance_engine.title.android",
                override: Self.row(content),
                overrideNotice: setup.engineNotices[platform],
                customAction: { request = content.action },
                customCancel: { setup.cancelEngine(platform) }
            )
            .instanceEngineRequest($request, engine: engine, controller: setup)
        }
    }

    /// Removing stays in Settings: nothing here takes away what was just set up.
    private static func row(_ content: InstanceEngineContent) -> PlatformSetupRowContent {
        PlatformSetupRowContent(
            identity: "engine-\(content.identity)", symbol: content.symbol, tint: content.tint,
            detail: content.detail, failed: content.failed,
            progress: content.working ? .indeterminate : .none, cancellable: content.cancellable,
            primary: content.action == .remove ? nil : content.actionTitle.map { .init(title: $0, action: .custom) }
        )
    }
}

/// The license before a download and the confirmation before a removal.
private struct InstanceEngineRequest: ViewModifier {
    @Binding var request: InstanceEngineContent.Action?
    let engine: InstanceEngine
    let controller: PlatformSetupController

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: presents { $0 == .install || $0 == .update }) {
                if let distribution = engine.distribution {
                    PlatformLicenseSheet(
                        controller: controller, platform: engine.platform, licenseIDs: [distribution.licenseID],
                        package: .init(name: engine.name, repository: engine.repository),
                        onAccept: { controller.installEngine(engine.platform) }
                    )
                }
            }
            .confirmationDialog(
                Text("instance_engine.remove.title \(engine.name)"), isPresented: presents { $0 == .remove }
            ) {
                Button("instance_engine.remove.confirm", role: .destructive) { controller.removeEngine(engine.platform) }
            } message: {
                Text(engine.platform == .ios ? "instance_engine.remove.message.ios" : "instance_engine.remove.message.android")
            }
    }

    private func presents(_ matches: @escaping (InstanceEngineContent.Action) -> Bool) -> Binding<Bool> {
        Binding(get: { request.map(matches) ?? false }, set: { if !$0 { request = nil } })
    }
}

private extension View {
    func instanceEngineRequest(
        _ request: Binding<InstanceEngineContent.Action?>, engine: InstanceEngine, controller: PlatformSetupController
    ) -> some View {
        modifier(InstanceEngineRequest(request: request, engine: engine, controller: controller))
    }
}
