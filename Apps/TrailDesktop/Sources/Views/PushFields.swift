import SwiftUI
import TrailAppUI

private extension PushField.Kind {
    var title: LocalizedStringResource {
        switch self {
        case .text: "push.kind.text"
        case .number: "push.kind.number"
        case .boolean: "push.kind.boolean"
        case .object: "push.kind.object"
        case .array: "push.kind.array"
        case .null: "push.kind.null"
        }
    }
}

/// Each container owns its add menu, so inserting at the app level and inside aps are distinct.
struct PushFields: View {
    @Binding var parent: PushField
    let android: Bool
    var depth = 0
    @State private var closed = Set<UUID>()
    @State private var hovered: UUID?

    // Let short keys leave space for values. Long keys can wrap without hiding their suffix.
    private func keyWidth(_ field: PushField) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: field.kind.container ? .medium : .regular)
        return max(52, ceil((field.key as NSString).size(withAttributes: [.font: font]).width) + 10)
    }

    private var suggestions: [PushField] {
        guard parent.kind == .object else { return [] }
        let options: [PushField]
        if android {
            if depth == 0 {
                options = [PushField(key: "notification", kind: .object, children: [
                    PushField(key: "title"), PushField(key: "body"),
                ]), PushField(key: "data", kind: .object)]
            } else if depth == 1 && parent.key == "notification" {
                options = ["title", "body"].map { PushField(key: $0) }
            } else {
                options = []
            }
        } else if depth == 1 && parent.key == "aps" {
            options = [
                PushField(key: "alert", kind: .object, children: [PushField(key: "title"), PushField(key: "body")]),
                PushField(key: "badge", kind: .number, value: "1"), PushField(key: "sound", value: "default"),
                PushField(key: "category"), PushField(key: "thread-id"),
                PushField(key: "mutable-content", kind: .number, value: "1"),
                PushField(key: "content-available", kind: .number, value: "1")
            ]
        } else if depth == 2 && parent.key == "alert" {
            options = ["title", "subtitle", "body", "launch-image", "loc-key"].map { PushField(key: $0) }
        } else if depth == 0 {
            options = [PushField(key: "aps", kind: .object)]
        } else {
            options = []
        }
        let used = Set(parent.children.map(\.key))
        return options.filter { !used.contains($0.key) }
    }

    private var allowsCustomFields: Bool {
        !android || (depth == 1 && parent.key == "data")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach($parent.children) { $field in
                // Only protect the first aps. A custom object renamed to aps must remain removable.
                let isAPS = !android && depth == 0 && field.kind == .object && parent["aps"]?.id == field.id
                let expanded = !closed.contains(field.id)
                HStack(spacing: 6) {
                    if field.kind.container {
                        Button {
                            if expanded { closed.insert(field.id) } else { closed.remove(field.id) }
                        } label: {
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.caption.bold()).frame(width: 12)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(
                            expanded ? Text("push.collapse \(field.key)") : Text("push.expand \(field.key)")
                        )
                    }
                    if isAPS || (android && (depth == 0 || (depth == 1 && parent.key == "notification"))) {
                        Text(verbatim: field.key).fontWeight(field.kind.container ? .medium : .regular)
                    } else if parent.kind == .array {
                        Text(verbatim: "[\(parent.children.firstIndex { $0.id == field.id } ?? 0)]")
                            .foregroundStyle(.secondary)
                    } else {
                        TextField("push.key", text: $field.key, axis: .vertical)
                            .labelsHidden().textFieldStyle(.plain)
                            .fontWeight(field.kind.container ? .medium : .regular)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(minWidth: 52, maxWidth: min(166, keyWidth(field)), alignment: .leading)
                            .layoutPriority(1)
                    }
                    if field.kind.container {
                        Spacer(minLength: 0)
                        Text("push.items \(field.children.count)")
                            .font(.callout).foregroundStyle(.secondary).fixedSize()
                        PushFields(parent: $field, android: android, depth: depth + 1)
                            .addButton { closed.remove(field.id) }
                    } else {
                        scalar($field)
                    }
                    if !isAPS {
                        Menu {
                            if !android {
                                Picker("push.kind", selection: Binding(get: { field.kind }, set: { field.change(to: $0) })) {
                                    ForEach(PushField.Kind.allCases) { kind in
                                        Text(kind.title).tag(kind)
                                    }
                                }
                                .pickerStyle(.inline)
                                .disabled(field.kind.container && !field.children.isEmpty)
                                Divider()
                            }
                            Button("action.delete", systemImage: "trash", role: .destructive) {
                                let id = field.id
                                parent.children.removeAll { $0.id == id }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .foregroundStyle(.secondary)
                        }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .opacity(hovered == field.id ? 1 : 0.45)
                        .help(Text(field.kind.title))
                        .accessibilityLabel("push.options \(field.key)")
                    }
                }
                .frame(minHeight: 31)
                .padding(.vertical, 1)
                .contentShape(Rectangle())
                .onHover { isOver in hovered = isOver ? field.id : nil }
                if field.kind.container && expanded {
                    PushFields(parent: $field, android: android, depth: depth + 1)
                        .padding(.leading, depth < 4 ? 13 : 0)
                }
                if depth == 0 { Divider() }
            }
            if depth == 0 {
                if android, let index = parent.children.firstIndex(where: { $0.key == "data" && $0.kind == .object }),
                   suggestions.isEmpty {
                    Button("push.add", systemImage: "plus") {
                        let id = parent.children[index].id
                        parent.children[index].children.append(PushField(key: ""))
                        closed.remove(id)
                    }
                    .buttonStyle(.link)
                    .frame(minHeight: 32)
                } else {
                    addControl.frame(minHeight: 32)
                }
            }
        }
    }

    @ViewBuilder
    private func scalar(_ field: Binding<PushField>) -> some View {
        switch field.wrappedValue.kind {
        case .boolean:
            Spacer(minLength: 0)
            Toggle(field.wrappedValue.key, isOn: Binding(
                get: { field.wrappedValue.value == "true" },
                set: { field.wrappedValue.value = $0 ? "true" : "false" }
            )).labelsHidden().toggleStyle(.switch).controlSize(.small)
        case .null:
            Spacer()
            Text(verbatim: "null").font(.body.monospaced()).foregroundStyle(.secondary)
        default:
            TextField("push.value", text: field.value, axis: .vertical)
                .labelsHidden().textFieldStyle(.plain)
                .lineLimit(1...4).multilineTextAlignment(.trailing)
                .frame(minWidth: 56, alignment: .trailing)
                .foregroundStyle(.secondary)
                .accessibilityLabel("push.field_value \(field.wrappedValue.key)")
        }
    }

    @ViewBuilder
    private func addButton(_ expand: @escaping () -> Void) -> some View {
        let options = suggestions
        if options.isEmpty && allowsCustomFields {
            Button("push.add", systemImage: "plus") {
                parent.children.append(PushField(key: ""))
                expand()
            }
            .buttonStyle(.borderless).labelStyle(.iconOnly)
            .help("push.add_to \(parent.key)")
        } else if !options.isEmpty {
            Menu {
                ForEach(options) { option in
                    Button(option.key) {
                        parent.children.append(option)
                        expand()
                    }
                }
                if allowsCustomFields {
                    Divider()
                    Button("push.custom") {
                        parent.children.append(PushField(key: ""))
                        expand()
                    }
                }
            } label: {
                Image(systemName: "plus")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("push.add_to \(parent.key)")
            .help("push.add_to \(parent.key)")
        }
    }

    @ViewBuilder
    private var addControl: some View {
        let options = suggestions
        let label: LocalizedStringResource = parent.kind == .array ? "push.add_item" : "push.add"
        if options.isEmpty && allowsCustomFields {
            Button { parent.children.append(PushField(key: "")) } label: {
                Label { Text(label) } icon: { Image(systemName: "plus") }
            }
            .buttonStyle(.link)
        } else if !options.isEmpty {
            Menu {
                ForEach(options) { option in
                    Button(option.key) { parent.children.append(option) }
                }
                if allowsCustomFields {
                    Divider()
                    Button("push.custom") { parent.children.append(PushField(key: "")) }
                }
            } label: {
                Label { Text(label) } icon: { Image(systemName: "plus") }
                    .foregroundStyle(Color.accentColor)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
    }
}
