import AppKit
import SwiftUI
import TrailClient
import TrailMirror

/// One inspector for the target's reader, limited to commands that it can run.
struct ScreenReaderInspectorView: View {
    let controller: ScreenReaderController
    let platform: DesktopDevicePlatform
    /// Opens the Elements tool on this normalized point of the screen.
    let showInElements: (CGPoint) -> Void

    /// The platform's reader, or Samsung's own TalkBack when that is the one on this device.
    private var name: LocalizedStringResource {
        if controller.isInstance { return "instance.reader.title" }
        return controller.state?.variant == .samsung ? "screen_reader.name.talkback_samsung" : platform.screenReaderName
    }

    var body: some View {
        content
    }

    @ViewBuilder private var content: some View {
        switch controller.availability {
        case .idle, .loading:
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .failed(error):
            ContentUnavailableView {
                Label("screen_reader.unavailable_title", symbol: "trail.warning")
            } description: {
                Text(error.localizationKey)
            }
        case .noReader, .unsupported, .ready:
            form
        }
    }

    private var form: some View {
        Form {
            Section {
                PendingToggle(
                    isOn: controller.isEnabled,
                    pending: controller.pendingEnabled,
                    set: { controller.setEnabled($0) }
                ) {
                    Text(name)
                }
                .disabled(controller.availability != .ready)
                // The restore note lives in the tooltip: it happens later, off this screen.
                .help(controller.isInstance ? Text("instance.reader.help") : Text("screen_reader.toggle_help \(Text(name))"))
            } footer: {
                if controller.availability == .noReader {
                    Text("screen_reader.unavailable \(Text(name))")
                } else if controller.availability == .unsupported {
                    Text("screen_reader.unsupported \(Text(name))")
                } else if let error = controller.lastError {
                    Text(error.localizationKey)
                        .foregroundStyle(.secondary)
                } else if controller.lastCommandHadNoEffect {
                    Text("screen_reader.no_effect \(Text(name))")
                        .foregroundStyle(.secondary)
                } else if let error = controller.followError {
                    Text(error.localizationKey)
                        .foregroundStyle(.secondary)
                } else if controller.isInstance {
                    Text("instance.reader.help")
                }
            }

            if controller.isEnabled {
                // Focus and commands in one section without a header: the commands act on it.
                Section {
                    focusRow
                    ScreenReaderCommandRows(controller: controller, platform: platform)
                }
                if controller.speechRate != nil || controller.captionPanel != nil {
                    Section {
                        if let rate = controller.speechRate {
                            ScreenReaderSpeechRateRow(
                                rate: rate,
                                pending: controller.pendingSpeechRate,
                                set: { controller.setSpeechRate($0) }
                            )
                        }
                        if let panel = controller.captionPanel {
                            PendingToggle(
                                isOn: panel,
                                pending: controller.pendingCaptionPanel,
                                set: { controller.setCaptionPanel($0) }
                            ) {
                                Text("screen_reader.caption_panel")
                            }
                            .help(Text("screen_reader.caption_panel_help"))
                        }
                    }
                }
                speechSection
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Focus

    /// The element under the cursor, with its role icon and name as its row in the Elements tree.
    /// "Activate" is a split button: a click activates; the arrow holds long press and Magic Tap.
    @ViewBuilder private var focusRow: some View {
        if let cursor = controller.cursor {
            let node = controller.cursorNode
            let title = cursor.label ?? node?.label ?? cursor.elementID ?? ""
            Label {
                HStack(spacing: 6) {
                    Text(verbatim: title)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if controller.supports(.activate) {
                        if controller.supports(.longPress) {
                            activationMenu
                        } else {
                            Button {
                                controller.perform(.activate)
                            } label: {
                                Text(ScreenReaderCommandRows.title(.activate))
                            }
                            .fixedSize()
                            .help(ScreenReaderShortcut.activate.help(Text(ScreenReaderCommandRows.title(.activate))))
                        }
                    }
                }
            } icon: {
                Image(symbol: node.map { AccessibilityElementTree(node: $0, children: []).systemImage } ?? "trail.reader-cursor")
                    .foregroundStyle(.secondary)
            }
            .help(Text(verbatim: [title, node?.role, node?.identifier ?? cursor.elementID].compactMap { $0 }.joined(separator: "\n")))
            .contextMenu {
                if let frame = cursor.frame {
                    Button("screen_reader.show_in_elements", symbol: "trail.elements") {
                        showInElements(CGPoint(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2))
                    }
                }
                if let identifier = node?.identifier ?? cursor.elementID {
                    Button("screen_reader.copy_identifier") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(identifier, forType: .string)
                    }
                }
            }
        } else {
            Text("screen_reader.no_focus")
                .foregroundStyle(.secondary)
        }
    }

    private var activationMenu: some View {
        Menu {
            commandButton(.longPress)
            Divider()
            commandButton(.magicTap)
                .help(Text("screen_reader.magic_tap_help"))
        } label: {
            Text(ScreenReaderCommandRows.title(.activate))
        } primaryAction: {
            controller.perform(.activate)
        }
        .menuStyle(.button)
        .fixedSize()
        .help(ScreenReaderShortcut.activate.help(Text(ScreenReaderCommandRows.title(.activate))))
    }

    private func commandButton(_ command: ScreenReaderCommand) -> some View {
        Button {
            controller.perform(command)
        } label: {
            Label {
                Text(ScreenReaderCommandRows.title(command))
            } icon: {
                Image(symbol: ScreenReaderCommandRows.symbol(command))
            }
        }
    }

    // MARK: Speech

    /// Same header as the crash sections: title, then a borderless text button in the accent.
    private var speechSection: some View {
        Section {
            if controller.speech.isEmpty {
                Text("screen_reader.speech_empty")
                    .foregroundStyle(.secondary)
            }
            ForEach(controller.speech) { entry in
                ScreenReaderSpeechRow(entry: entry)
            }
        } header: {
            HStack {
                Text("screen_reader.speech")
                Spacer()
                if !controller.speech.isEmpty {
                    // Text, not a trash icon: a lone icon in a header reads as "delete this item".
                    Button("screen_reader.clear", action: controller.clearSpeech)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.tint)
                        .help(Text("screen_reader.clear_help"))
                        .keyboardShortcut("k", modifiers: .command)
                }
            }
        }
    }
}

// MARK: - Commands

/// Two titled rows under the focus row. Navigation: first/previous/next/last as icons, and a
/// pull-down with Back (escape) and the four page scrolls. Rotor (Reading Control on Android): the
/// option it is on, right against ‹ › that change it and ↑ ↓ that move by it.
struct ScreenReaderCommandRows: View {
    let controller: ScreenReaderController
    let platform: DesktopDevicePlatform

    var body: some View {
        LabeledContent {
            HStack {
                group(.first, .previous, .next, .last)
                if controller.supports(.escape) { navigationMenu }
            }
        } label: {
            Text("screen_reader.navigation")
        }
        if controller.supports(.rotorNext) {
            // The option it is on goes under the title (beside the buttons it pushed the title onto its
            // own line); the buttons sit at the middle of the two lines.
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(platform == .android ? LocalizedStringResource("screen_reader.reading_control") : "screen_reader.rotor")
                    if let option = controller.rotorOption {
                        Text(verbatim: option)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                group(.rotorPrevious, .rotorNext)
                group(.rotorUp, .rotorDown)
            }
        }
    }

    private var navigationMenu: some View {
        ControlGroup {
            Menu {
                button(.escape)
                Divider()
                ForEach([ScreenReaderCommand.scrollUp, .scrollDown, .scrollLeft, .scrollRight], id: \.self) { command in
                    button(command)
                }
            } label: {
                Label {
                    Text("screen_reader.more_navigation")
                } icon: {
                    Image(systemName: "ellipsis")
                }
            }
            .help(Text("screen_reader.more_navigation_help"))
        }
        .labelStyle(.iconOnly)
        .fixedSize()
    }

    private func group(_ commands: ScreenReaderCommand...) -> some View {
        ControlGroup {
            ForEach(commands.filter { controller.supports($0) }, id: \.self) { command in
                button(command)
                    .help(help(command))
            }
        }
        .labelStyle(.iconOnly)
        .fixedSize()
    }

    private func button(_ command: ScreenReaderCommand) -> some View {
        Button {
            controller.perform(command)
        } label: {
            Label {
                Text(Self.title(command))
            } icon: {
                Image(symbol: Self.symbol(command))
            }
        }
    }

    /// Item buttons name the option they move by.
    private func help(_ command: ScreenReaderCommand) -> Text {
        var title = Text(Self.title(command))
        if [.rotorUp, .rotorDown].contains(command), let option = controller.rotorOption {
            title = Text("screen_reader.rotor_item_help \(title) \(option)")
        }
        return ScreenReaderShortcut.allCases.first { $0.command == command }?.help(title) ?? title
    }

    static func title(_ command: ScreenReaderCommand) -> LocalizedStringResource {
        switch command {
        case .next: "screen_reader.command.next"
        case .previous: "screen_reader.command.previous"
        case .first: "screen_reader.command.first"
        case .last: "screen_reader.command.last"
        case .activate: "screen_reader.command.activate"
        case .longPress: "screen_reader.command.long_press"
        case .rotorNext: "screen_reader.command.rotor_next"
        case .rotorPrevious: "screen_reader.command.rotor_previous"
        case .rotorDown: "screen_reader.command.rotor_down"
        case .rotorUp: "screen_reader.command.rotor_up"
        case .scrollUp: "screen_reader.command.scroll_up"
        case .scrollDown: "screen_reader.command.scroll_down"
        case .scrollLeft: "screen_reader.command.scroll_left"
        case .scrollRight: "screen_reader.command.scroll_right"
        case .escape: "screen_reader.command.escape"
        case .magicTap: "screen_reader.command.magic_tap"
        }
    }

    static func symbol(_ command: ScreenReaderCommand) -> String {
        switch command {
        case .next: "chevron.right"
        case .previous: "chevron.left"
        case .first: "chevron.left.to.line"
        case .last: "chevron.right.to.line"
        case .activate: "trail.use"
        case .longPress: "hand.point.up"
        case .rotorNext: "chevron.right"
        case .rotorPrevious: "chevron.left"
        case .rotorDown: "chevron.down"
        case .rotorUp: "chevron.up"
        case .scrollUp: "arrow.up"
        case .scrollDown: "arrow.down"
        case .scrollLeft: "arrow.left"
        case .scrollRight: "arrow.right"
        case .escape: "arrow.uturn.backward"
        case .magicTap: "sparkles"
        }
    }
}

// MARK: - Speech rate

/// The reader's speech rate, as Settings > Text Size: title and value on one line, the slider
/// below across the row with a tortoise and a hare at its ends. The value is the reader's own
/// ("50%" on VoiceOver, the slider's position; "1.00 ×" on TalkBack). Written when released.
private struct ScreenReaderSpeechRateRow: View {
    let rate: ScreenReaderSpeechRate
    let pending: Double?
    let set: (Double) -> Void

    /// While dragging, the slider's own value; otherwise the device's (or the one applying).
    @State private var dragging: Double?
    @State private var editing = false

    private var shown: Double { dragging ?? pending ?? rate.value }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                valueText
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } label: {
                Text("screen_reader.speech_rate")
            }
            Slider(
                // A drag writes when released; a keyboard or VoiceOver step writes at once.
                value: Binding(get: { shown }, set: { value in
                    if editing { dragging = value } else { set(value) }
                }),
                in: rate.minimum ... rate.maximum,
                step: rate.step
            ) {
                Text("screen_reader.speech_rate")
            } minimumValueLabel: {
                Image(symbol: "trail.slow")
                    .accessibilityHidden(true)
            } maximumValueLabel: {
                Image(symbol: "trail.fast")
                    .accessibilityHidden(true)
            } onEditingChanged: { isEditing in
                editing = isEditing
                guard !isEditing, let value = dragging else { return }
                set(value)
                dragging = nil
            }
            .labelsHidden()
            .accessibilityValue(valueText)
        }
    }

    private var valueText: Text {
        switch rate.scale {
        case .percent:
            Text(shown / 100, format: .percent.precision(.fractionLength(0)))
        case .multiplier:
            Text(verbatim: shown.formatted(.number.precision(.fractionLength(2))) + " ×")
        }
    }
}

// MARK: - Speech row

/// One piece of feedback: its phrases in order, wrapped up to three lines. A small secondary icon
/// says where it came from when the device tells (none otherwise, no placeholder space); the origin
/// and time live in the tooltip. Only a cut shows under it.
private struct ScreenReaderSpeechRow: View {
    let entry: ScreenReaderSpeechEntry

    private var text: String { entry.phrases.joined(separator: " · ") }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let origin = entry.origin {
                Image(symbol: origin.symbol)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text(origin.title))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: text)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                if entry.interrupted {
                    Text("screen_reader.interrupted")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .help(tooltip)
    }

    private var tooltip: Text {
        let time = Text(entry.timestamp, format: .dateTime.hour().minute().second())
        let phrases = Text(verbatim: entry.phrases.joined(separator: "\n"))
        if let origin = entry.origin {
            return Text("screen_reader.speech_tooltip_origin \(Text(origin.title)) \(time) \(phrases)")
        }
        return Text("screen_reader.speech_tooltip \(phrases) \(time)")
    }
}

private extension ScreenReaderUtteranceOrigin {
    var symbol: String {
        switch self {
        case .element: "trail.reader-cursor"
        case .announcement: "trail.announcement"
        case .system: "trail.settings"
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .element: "screen_reader.origin.element"
        case .announcement: "screen_reader.origin.announcement"
        case .system: "screen_reader.origin.system"
        }
    }
}
