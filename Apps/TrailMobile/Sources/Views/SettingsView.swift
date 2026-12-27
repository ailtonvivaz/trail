import SwiftUI
import TrailAppUI
import TrailMirror

struct SettingsView: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var forgetting: RemoteHost?

    var body: some View {
        NavigationStack {
            Form {
                Section("settings.macs") {
                    ForEach(store.hosts) { host in
                        HStack(spacing: 12) {
                            Image(symbol: "trail.computer")
                                .foregroundStyle(host.isUp ? Color.accentColor : Color.secondary)
                                .frame(width: 28)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: host.name)
                                HostStatusLabel(state: host.state)
                            }
                            Spacer()
                            // Why the Mac is not connected and what helps; the row only names it.
                            HostNoticeButton(host: host)
                        }
                        // The system's own places for a row's actions: swipe to forget, and
                        // everything in the context menu.
                        .swipeActions {
                            Button("settings.mac.forget", role: .destructive) { forgetting = host }
                        }
                        .contextMenu {
                            HostActions(host: host, forgetting: $forgetting)
                        }
                    }
                    let addTitle: LocalizedStringResource = store.hosts.isEmpty ? "pairing.connect" : "settings.mac.add"
                    Button(addTitle, systemImage: "plus") {
                        store.addingMac = true
                        dismiss()
                    }
                }
                Section {
                    Toggle("settings.pip.automatic", isOn: Bindable(store).pictureInPictureStartsAutomatically)
                } header: {
                    Text("settings.pip")
                } footer: {
                    Text("settings.pip.footer")
                }
                Section {
                    LabeledContent("settings.version", value: Self.version)
                    NavigationLink("acknowledgments.title") {
                        AcknowledgmentsView()
                    }
                }
            }
            // A new list when the set of Macs changes, never a row removed in place: UIKit's batch
            // update miscounted Settings' rows when a Mac was forgotten and crashed the app ("invalid
            // number of items in section 0").
            .id(store.hosts.map(\.id))
            .navigationTitle("settings.title")
            .navigationBarTitleDisplayMode(.inline)
            // iOS 27 defaults the edge under the toolbar to hard; soft reads better.
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
            .forgetMacConfirmation($forgetting)
        }
    }

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
}
