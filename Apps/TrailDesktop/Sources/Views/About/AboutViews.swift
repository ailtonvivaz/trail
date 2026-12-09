import SwiftUI
import TrailAppUI

/// The scenes of Trail's About window and its Acknowledgments window (opened with `openWindow`).
enum AboutWindowScene {
    static let about = "about"
    static let acknowledgments = "acknowledgments"
}

/// About Trail: the icon, the name, the version and the button for the acknowledgments window.
struct AboutView: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 6) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
            Text(verbatim: "Trail")
                .font(.title2.bold())
            Text(verbatim: Self.versionText)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Button("acknowledgments.button") {
                openWindow(id: AboutWindowScene.acknowledgments)
            }
            .padding(.top, 12)
        }
        .padding(.horizontal, 40)
        .padding(.top, 8)
        .padding(.bottom, 24)
        .frame(width: 300)
    }

    private static var versionText: String {
        let info = Bundle.main.infoDictionary
        return String(
            format: String(localized: "about.version"),
            info?["CFBundleShortVersionString"] as? String ?? "",
            info?["CFBundleVersion"] as? String ?? ""
        )
    }
}

/// Components first (name bold, holder and license secondary), by group; the license texts after,
/// each with its title. The data is shown as the notices file words it, selectable.
struct AcknowledgmentsView: View {
    @State private var acknowledgments: Acknowledgments?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if let acknowledgments {
                    Text("acknowledgments.intro")
                        .foregroundStyle(.secondary)
                    ForEach(acknowledgments.groups.indices, id: \.self) { groupIndex in
                        let group = acknowledgments.groups[groupIndex]
                        Text(verbatim: group.title)
                            .font(.title3.bold())
                            .padding(.top, 10)
                        ForEach(group.items.indices, id: \.self) { itemIndex in
                            let item = group.items[itemIndex]
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: item.name).font(.headline)
                                if !item.detail.isEmpty {
                                    Text(verbatim: item.detail).foregroundStyle(.secondary)
                                }
                            }
                        }
                        ForEach(group.notes.indices, id: \.self) { noteIndex in
                            Text(verbatim: group.notes[noteIndex]).foregroundStyle(.secondary)
                        }
                    }
                    Text("acknowledgments.license_texts")
                        .font(.title3.bold())
                        .padding(.top, 10)
                    ForEach(acknowledgments.licenseTexts.indices, id: \.self) { index in
                        let license = acknowledgments.licenseTexts[index]
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: license.title).font(.headline)
                            Text(verbatim: license.text)
                        }
                        .padding(.bottom, 6)
                    }
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .frame(minWidth: 420, minHeight: 360)
        .task { acknowledgments = Acknowledgments.load() }
    }
}
