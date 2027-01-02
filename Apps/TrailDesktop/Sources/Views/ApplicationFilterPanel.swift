import AppKit
import SwiftUI
import TrailMirror

/// The identifier is the filter key. Two builds may have the same display name, and an app for iOS
/// and its Android version may even share their identifier: they are two apps here.
struct FilterChoice: Identifiable {
    let id: String
    let title: String
    var subtitle: String?
    var icon: DesktopApplicationIcon?
    var count = 0

    static func appKey(_ application: String, on platform: DeviceFilter.Platform?) -> String {
        switch platform {
        case .iOS: "ios/" + application
        case .android: "android/" + application
        case .all, nil: application
        }
    }

    static func app(
        _ application: String, name: String, on platform: DeviceFilter.Platform?, icon: DesktopApplicationIcon? = nil
    ) -> Self {
        let details = [platform.map { String(localized: $0.localizedTitle) }, application == name ? nil : application]
        let subtitle = details.compactMap { $0 }.joined(separator: " · ")
        return Self(
            id: appKey(application, on: platform), title: name, subtitle: subtitle.isEmpty ? nil : subtitle, icon: icon
        )
    }

    static func sorted(_ choices: [String: Self]) -> [Self] {
        choices.values.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

/// A native checkbox sits beside the whole row. A multiline Toggle label would align
/// the checkbox to the first baseline instead of the center of the app icon.
private struct FilterChoices: View {
    let rows: [FilterChoice]
    @Binding var selected: Set<String>
    var showsIcons = false

    private func included(_ row: FilterChoice) -> Binding<Bool> {
        Binding(
            get: { selected.contains(row.id) },
            set: { on in
                if on { selected.insert(row.id) } else { selected.remove(row.id) }
            }
        )
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(rows) { row in
                    HStack(spacing: 8) {
                        Toggle(isOn: included(row)) {
                            Text(verbatim: [row.title, row.subtitle, row.count.formatted()].compactMap { $0 }.joined(separator: ", "))
                        }
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        HStack(spacing: 9) {
                            if showsIcons { ApplicationIcon(icon: row.icon, size: 30) }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: row.title).lineLimit(1).truncationMode(.middle)
                                if let subtitle = row.subtitle {
                                    Text(verbatim: subtitle)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            Spacer(minLength: 4)
                            Text(row.count, format: .number).monospacedDigit().foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: showsIcons ? 46 : 30, alignment: .leading)
                        .contentShape(.rect)
                        .onTapGesture { included(row).wrappedValue.toggle() }
                        .accessibilityHidden(true)
                    }
                    .help(Text(verbatim: [row.title, row.subtitle].compactMap { $0 }.joined(separator: "\n")))
                    if row.id != rows.last?.id { Divider().padding(.leading, showsIcons ? 64 : 24) }
                }
            }
            .padding(.horizontal, 6)
        }
        .frame(height: CGFloat(min(rows.count, showsIcons ? 6 : 4)) * (showsIcons ? 47 : 31))
        .scrollBounceBehavior(.basedOnSize)
    }
}

struct DeviceFilterChoices: View {
    let devices: [FilterChoice]
    @Binding var selected: Set<String>

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("filters.devices").font(.headline)
                Spacer()
                if !selected.isEmpty {
                    Button("filters.all") { selected.removeAll() }
                        .buttonStyle(.link)
                        .accessibilityLabel(Text("captures.filter.all_devices"))
                }
            }
            GroupBox { FilterChoices(rows: devices, selected: $selected) }
        }
    }
}

struct ApplicationFilterPanel<Scope: View>: View {
    let apps: [FilterChoice]
    @Binding var selected: Set<String>
    let visible: Int
    let total: Int
    let hasFilters: Bool
    let clear: () -> Void
    @ViewBuilder let scope: () -> Scope
    @State private var query = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var matches: [FilterChoice] {
        guard apps.count > 6, !query.isEmpty else { return apps }
        return apps.filter { $0.title.localizedStandardContains(query) || $0.id.localizedStandardContains(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            scope()
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("inspector.applications").font(.headline)
                    Spacer()
                    if !selected.isEmpty {
                        Button("filters.all") {
                            selected.removeAll()
                            query = ""
                        }
                        .buttonStyle(.link)
                        .accessibilityLabel(Text("captures.filter.all_apps"))
                    }
                }
                if apps.count > 6 {
                    FilterSearchField(prompt: "filters.search_apps", text: $query)
                        .frame(height: 24)
                }
                GroupBox {
                    if matches.isEmpty {
                        Text(apps.isEmpty ? LocalizedStringResource("apps.empty.title") : "filters.no_matches")
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                    } else {
                        FilterChoices(rows: matches, selected: $selected, showsIcons: true)
                    }
                }
            }
            HStack(spacing: 12) {
                Text("filters.count \(visible) \(total)")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("filters.clear") {
                    clear()
                    query = ""
                }
                .disabled(!hasFilters && query.isEmpty)
            }
        }
        .controlSize(.regular)
        .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: hasFilters)
        .padding(18)
        .frame(width: 332)
        .background {
            Color(nsColor: NSColor.windowBackgroundColor.withAlphaComponent(1)).ignoresSafeArea()
        }
    }
}
