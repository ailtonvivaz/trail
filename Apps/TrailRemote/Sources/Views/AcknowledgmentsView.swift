import SwiftUI
import TrailAppUI

/// Settings › Acknowledgments: the third-party components by group (name, then holder and license),
/// and the license texts after them. The data is shown as the notices file words it, selectable.
struct AcknowledgmentsView: View {
    @State private var acknowledgments: Acknowledgments?

    var body: some View {
        List {
            if let acknowledgments {
                Section {
                    Text("acknowledgments.intro")
                        .foregroundStyle(.secondary)
                }
                ForEach(acknowledgments.groups.indices, id: \.self) { groupIndex in
                    let group = acknowledgments.groups[groupIndex]
                    Section {
                        ForEach(group.items.indices, id: \.self) { itemIndex in
                            let item = group.items[itemIndex]
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: item.name)
                                    .font(.headline)
                                if !item.detail.isEmpty {
                                    Text(verbatim: item.detail)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .textSelection(.enabled)
                        }
                        ForEach(group.notes.indices, id: \.self) { noteIndex in
                            Text(verbatim: group.notes[noteIndex])
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    } header: {
                        Text(verbatim: group.title)
                    }
                }
                Section {
                    ForEach(acknowledgments.licenseTexts.indices, id: \.self) { index in
                        let license = acknowledgments.licenseTexts[index]
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: license.title)
                                .font(.headline)
                            Text(verbatim: license.text)
                                .font(.footnote.monospaced())
                        }
                        .textSelection(.enabled)
                    }
                } header: {
                    Text("acknowledgments.license_texts")
                }
            }
        }
        .navigationTitle("acknowledgments.title")
        .navigationBarTitleDisplayMode(.inline)
        .task { acknowledgments = Acknowledgments.load() }
    }
}
