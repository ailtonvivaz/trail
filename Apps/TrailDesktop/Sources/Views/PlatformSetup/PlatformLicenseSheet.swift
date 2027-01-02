import SwiftUI
import TrailClient

/// The license behind a platform setup. With `onAccept` it is the consent sheet (Cancel / Accept
/// and Download, no default button: Return accepts nothing); without it, a read-only view with
/// Done. One subhead per license id; the texts come from the daemon (the manifest's own), so they
/// are data.
struct PlatformLicenseSheet: View {
    let controller: PlatformSetupController
    let platform: DevicePlatform
    let licenseIDs: [String]
    /// A product of its own (an app instance engine) instead of the Android SDK's packages.
    var package: Package?
    var onAccept: (@MainActor () -> Void)?

    struct Package {
        /// The product's name and the `owner/project` it is released from: data, never translated.
        var name: String
        var repository: String?
    }

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                if let package {
                    Text(verbatim: "\(package.name) · Apache License 2.0").font(.headline)
                    if let repository = package.repository {
                        Text("instance_engine.license.source \(package.name) \(repository)")
                            .font(.callout)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("platform_setup.license.title").font(.headline)
                }
            }
            .padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(licenseIDs, id: \.self) { id in
                        VStack(alignment: .leading, spacing: 8) {
                            if package == nil { licenseTitle(id).font(.subheadline.weight(.semibold)) }
                            licenseText(id)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            Divider()
            HStack {
                Spacer()
                if let onAccept {
                    Button("action.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("platform_setup.license.accept") {
                        dismiss()
                        onAccept()
                    }
                } else {
                    Button("platform_setup.license.done") { dismiss() }
                }
            }
            .padding()
        }
        .frame(width: 520, height: 420)
        .task {
            for id in licenseIDs { await controller.readLicense(platform: platform, id: id) }
        }
    }

    @ViewBuilder
    private func licenseText(_ id: String) -> some View {
        if let text = controller.licenseTexts[id] {
            Text(verbatim: text)
                .font(.callout)
                .textSelection(.enabled)
        } else if controller.licenseFailures.contains(id) {
            Text("platform_setup.error.license")
                .font(.callout)
                .foregroundStyle(.red)
        } else {
            ProgressView().controlSize(.small)
        }
    }

    /// Friendly title for the license ids the manifest declares; unknown ids show verbatim.
    @ViewBuilder
    private func licenseTitle(_ id: String) -> some View {
        switch id {
        case "android-sdk-license": Text("platform_setup.license.name.sdk")
        case "android-sdk-arm-dbt-license": Text("platform_setup.license.name.arm_dbt")
        default: Text(verbatim: id)
        }
    }
}
