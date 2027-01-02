import AppKit
import SwiftUI
import TrailLogging
import TrailMirror
import UniformTypeIdentifiers

extension View {
    func instanceDialogs(state: DesktopAppState) -> some View {
        modifier(InstanceDialogs(state: state, board: state.instanceBoard))
    }
}

private struct InstanceDialogs: ViewModifier {
    let state: DesktopAppState
    @Bindable var board: InstanceBoard

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $board.presentingCreator) { NewInstanceSheet(state: state) }
            .confirmationDialog(
                Text("instance.discard_many.title \(board.pendingDiscard.count)"),
                isPresented: Binding(
                    get: { !board.pendingDiscard.isEmpty },
                    set: { if !$0 { board.pendingDiscard.removeAll() } }
                ),
                titleVisibility: .visible,
                presenting: board.pendingDiscard
            ) { ids in
                Button("instance.discard_many.confirm", role: .destructive) {
                    state.confirmInstanceDiscards(ids)
                }
                Button("action.cancel", role: .cancel) { board.pendingDiscard.removeAll() }
            } message: { _ in
                Text("instance.discard_many.message")
            }
    }
}

struct InstanceLocalPort: Equatable {
    var text = ""

    private var digits: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var value: UInt16? {
        guard digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = UInt16(digits), port != 0 else { return nil }
        return port
    }

    var isValid: Bool { digits.isEmpty || value != nil }
}

private struct NewInstanceSheet: View {
    let state: DesktopAppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var target = false
    @State private var picker = false
    @State private var file: URL?
    @State private var count = 1
    @State private var localPort = InstanceLocalPort()
    @State private var deviceSound: Bool?
    @State private var metro = false
    @State private var foldable = false
    @State private var offline = false
    private var canUseMetro: Bool { file?.pathExtension == "app" && localPort.value != nil }
    @State private var problem: LocalizedStringResource?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("instance.new.title").font(.title2.bold())
            dropArea
            if let problem {
                Label { Text(problem) } icon: { Image(symbol: "trail.warning") }
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("instance.new.quantity")
                Spacer()
                Text(count, format: .number).monospacedDigit()
                Stepper("instance.new.quantity", value: $count, in: 1...Int.max)
                    .labelsHidden()
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("instance.port")
                    Spacer()
                    TextField("instance.port", text: $localPort.text, prompt: Text("instance.port.optional"))
                        .labelsHidden()
                        .monospacedDigit()
                        .frame(width: 100)
                }
                if localPort.isValid {
                    Text(portHelp)
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Label("instance.port.invalid", symbol: "trail.warning")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if file?.pathExtension == "apk" {
                Toggle("instance.new.foldable", isOn: $foldable)
                VStack(alignment: .leading, spacing: 5) {
                    Toggle("instance.new.offline", isOn: $offline)
                    Text("instance.new.offline.help")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if canUseMetro {
                VStack(alignment: .leading, spacing: 5) {
                    Toggle("instance.new.metro", isOn: $metro)
                    Text("instance.new.metro.help")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Toggle("instance.new.sound", isOn: Binding(
                    get: { deviceSound ?? state.settings.shownRecordsDeviceSound },
                    set: { deviceSound = $0 }
                ))
                Text("instance.new.sound.help")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text("instance.new.data")
                .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("action.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button {
                    guard let file else { return }
                    if state.openAppBuild(
                        Array(repeating: file, count: count), loopbackPort: localPort.value,
                        deviceSound: deviceSound, metro: canUseMetro && metro,
                        foldable: file.pathExtension == "apk" && foldable,
                        offline: file.pathExtension == "apk" ? offline : nil
                    ) {
                        dismiss()
                    } else {
                        problem = "instance.new.invalid"
                    }
                } label: {
                    if count == 1 { Text("instance.new.open") } else { Text("instance.new.open_many \(count)") }
                }
                .disabled(file == nil || problem != nil || !localPort.isValid)
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 418)
        .padding(24)
        .onChange(of: file) { _, _ in
            metro = false
            foldable = false
            offline = false
        }
        .onChange(of: localPort.value) { _, _ in metro = false }
        .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: canUseMetro)
        .animation(reduceMotion ? nil : .smooth(duration: 0.16), value: file)
    }

    /// iOS apps have no other network, so there a blank port means offline.
    private var portHelp: LocalizedStringResource {
        if localPort.value != nil { return "instance.port.allowed" }
        return file?.pathExtension == "app" ? "instance.port.offline" : "instance.port.closed"
    }

    private var dropArea: some View {
        VStack(spacing: 10) {
            if let file {
                Image(nsImage: NSWorkspace.shared.icon(forFile: file.path))
                    .resizable().scaledToFit().frame(width: 40, height: 40)
                    .accessibilityHidden(true)
                VStack(spacing: 3) {
                    Text(verbatim: InstanceBuild.name(of: file)).font(.headline).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 5) {
                        Text(file.pathExtension == "apk" ? LocalizedStringResource("device.filter.android") : "device.filter.ios")
                        Text(verbatim: "·")
                        Text(verbatim: file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    }
                    .foregroundStyle(.secondary)
                }
            } else {
                Image(systemName: "square.and.arrow.down").font(.system(size: 32)).foregroundStyle(.secondary)
                VStack(spacing: 3) {
                    Text("instance.new.drop").font(.headline)
                    Text("instance.new.formats").foregroundStyle(.secondary)
                }
            }
            Button(file == nil ? LocalizedStringResource("instance.new.choose") : "instance.new.other") {
                picker = true
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 176)
        .background(.quinary, in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(
                target ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.separator),
                style: StrokeStyle(lineWidth: target ? 2 : 1, dash: target ? [] : [5, 4])
            )
            .allowsHitTesting(false)
        }
        .dropDestination(for: URL.self, action: { files, _ -> Bool in
            guard files.count == 1, let url = files.first else {
                problem = "instance.new.one_file"
                return true
            }
            choose(url)
            return true
        }, isTargeted: { target = $0 })
        .fileImporter(
            isPresented: $picker,
            allowedContentTypes: [.applicationBundle, UTType(filenameExtension: "apk") ?? .data]
        ) { result in
            switch result {
            case let .success(file):
                choose(file)
            case let .failure(error):
                DesktopLog.runtime.debug("Selecting an app build failed code=\(error: error)")
                problem = "instance.new.invalid"
            }
        }
    }

    private func choose(_ file: URL) {
        guard InstanceBuild.accepts(file) else {
            problem = "instance.new.invalid"
            return
        }
        self.file = file
        problem = nil
    }
}
