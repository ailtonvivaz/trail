import AppKit
import SwiftUI
import TrailClient
import TrailMirror

@MainActor
extension ScreenReaderShortcut {
    var title: LocalizedStringResource {
        if let command { return ScreenReaderCommandRows.title(command) }
        return switch self {
        case .speakItem: "screen_reader.speak_item"
        case .captionPanel: "screen_reader.caption_panel"
        case .increaseSpeechRate: "screen_reader.increase_speech_rate"
        case .decreaseSpeechRate: "screen_reader.decrease_speech_rate"
        case .home: "command.home"
        default: "screen_reader.shortcuts"
        }
    }

    /// The keys as a menu draws them: "⌃⌥→".
    var keysText: String {
        let modifiers = keys.modifiers
        let symbols: [(EventModifiers, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return symbols.filter { modifiers.contains($0.0) }.map(\.1).joined() + keyText
    }

    private var keyText: String {
        switch keys.key {
        case .rightArrow: "→"
        case .leftArrow: "←"
        case .upArrow: "↑"
        case .downArrow: "↓"
        case .home: "↖"
        case .end: "↘"
        case .space: String(localized: "screen_reader.key.space")
        default:
            switch self {
            case .toggle: "F5"
            case .speakItem: "F3"
            case .captionPanel: "F10"
            default: String(keys.key.character).uppercased()
            }
        }
    }

    /// A button's help tag: its title, then the keys.
    func help(_ title: Text) -> Text {
        Text("screen_reader.shortcut_help \(title) \(keysText)")
    }
}

/// Device › Screen Reader: every command with its keys. The device's window takes the keys itself
/// (`ScreenReaderWindowKeys`); the menu answers them for the windows without it.
struct ScreenReaderMenu: View {
    let workspace: DeviceWorkspaceController?

    private var reader: ScreenReaderController? { workspace?.screenReader }
    private var isOn: Bool { workspace?.isReady == true && reader?.isEnabled == true }

    var body: some View {
        Menu("inspector.screen_reader") {
            Toggle(isOn: Binding(
                get: { reader?.isEnabled == true },
                set: { _ in run(.toggle) }
            )) {
                Text(workspace?.screenReaderName ?? "inspector.screen_reader")
            }
            .keyboardShortcut(ScreenReaderShortcut.toggle.keys)
            .disabled(workspace?.isReady != true || reader?.availability != .ready || reader?.pendingEnabled != nil)
            Divider()
            items(.next, .previous, .first, .last)
            Divider()
            items(.activate, .longPress, .magicTap, .escape, .speakItem)
            Divider()
            if reader?.supports(.rotorNext) != false {
                items(.rotorPrevious, .rotorNext, .rotorUp, .rotorDown)
                Divider()
            }
            Toggle("screen_reader.quick_nav", isOn: Binding(
                get: { reader?.isQuickNavOn == true },
                set: { reader?.setQuickNav($0) }
            ))
            .disabled(!isOn)
            if reader?.isInstance != true {
                Menu("screen_reader.scroll") {
                    ForEach([ScreenReaderCommand.scrollUp, .scrollDown, .scrollLeft, .scrollRight], id: \.self) { command in
                        Button { workspace?.performScreenReader(command) } label: { Text(ScreenReaderCommandRows.title(command)) }
                    }
                }
                .disabled(!isOn)
                Divider()
                Toggle(isOn: Binding(
                    get: { reader?.captionPanel == true },
                    set: { _ in run(.captionPanel) }
                )) {
                    Text(ScreenReaderShortcut.captionPanel.title)
                }
                .keyboardShortcut(ScreenReaderShortcut.captionPanel.keys)
                .disabled(!isOn || reader?.captionPanel == nil)
                Group { items(.increaseSpeechRate, .decreaseSpeechRate) }
                    .disabled(reader?.speechRate == nil)
            }
            Divider()
            items(.home)
            Divider()
            Button("screen_reader.shortcuts") { run(.shortcutList) }
                .keyboardShortcut(ScreenReaderShortcut.shortcutList.keys)
                .disabled(workspace == nil)
        }
    }

    private func items(_ shortcuts: ScreenReaderShortcut...) -> some View {
        ForEach(shortcuts.filter { workspace?.supportsReaderShortcut($0) != false }, id: \.self) { shortcut in
            Button { run(shortcut) } label: { Text(shortcut.title) }
                .keyboardShortcut(shortcut.keys)
                .disabled(!isOn)
        }
    }

    private func run(_ shortcut: ScreenReaderShortcut) {
        // Keys held down repeat; one press is one command.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        workspace?.run(shortcut)
    }
}

/// Quick Nav is on: the arrows go to the reader until it is turned off.
struct ScreenReaderQuickNavPill: View {
    let workspace: DeviceWorkspaceController

    var body: some View {
        CanvasStatusPill {
            Image(symbol: "trail.keyboard")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text("screen_reader.quick_nav")
                    .fontWeight(.medium)
                Text("screen_reader.quick_nav_detail \(Text(workspace.screenReaderName))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button("screen_reader.quick_nav_off", systemImage: "xmark") { workspace.screenReader.setQuickNav(false) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(Text("screen_reader.quick_nav_off"))
        }
    }
}

/// Every shortcut, in the grouped form of Settings.
struct ScreenReaderShortcutsSheet: View {
    let workspace: DeviceWorkspaceController
    @Environment(\.dismiss) private var dismiss

    private static let quickNav: [(ScreenReaderCommand, String)] = [
        (.next, "→"), (.previous, "←"),
        (.rotorPrevious, "↑ ←"), (.rotorNext, "↑ →"), (.rotorUp, "↑"), (.rotorDown, "↓"),
        (.activate, "↑ ↓"),
        (.scrollUp, "⌥↑"), (.scrollDown, "⌥↓"), (.scrollLeft, "⌥←"), (.scrollRight, "⌥→"),
    ]

    /// TalkBack has no caption panel.
    private var shortcuts: [ScreenReaderShortcut] {
        ScreenReaderShortcut.allCases.filter {
            $0 != .toggle && workspace.supportsReaderShortcut($0) && ($0 != .captionPanel || workspace.device.platform != .android)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                // Apart: it is the one that also works with the reader off.
                Section("screen_reader.shortcuts") {
                    row(workspace.screenReaderName, ScreenReaderShortcut.toggle.keysText)
                }
                Section {
                    ForEach(shortcuts, id: \.self) { shortcut in
                        row(shortcut.title, shortcut.keysText)
                    }
                } footer: {
                    Text("screen_reader.shortcuts.footer \(Text(workspace.screenReaderName))")
                }
                Section {
                    row("screen_reader.shortcuts.quick_nav_toggle", "← →")
                    ForEach(Self.quickNav.filter { workspace.screenReader.supports($0.0) }, id: \.0) { command, keys in
                        row(ScreenReaderCommandRows.title(command), keys)
                    }
                } header: {
                    Text("screen_reader.quick_nav")
                } footer: {
                    Text("screen_reader.shortcuts.quick_nav_footer \(Text(workspace.screenReaderName))")
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("platform_setup.license.done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 420, height: 560)
    }

    private func row(_ title: LocalizedStringResource, _ keys: String) -> some View {
        LabeledContent {
            Text(verbatim: keys)
        } label: {
            Text(title)
        }
    }
}

extension DeviceWorkspaceController {
    func supportsReaderShortcut(_ shortcut: ScreenReaderShortcut) -> Bool {
        guard let app = device.appInstance else { return true }
        guard app.operations.contains("get_screen_reader") else { return false }
        if let command = shortcut.command { return screenReader.supports(command) }
        switch shortcut {
        case .toggle: return app.operations.contains("set_screen_reader")
        case .home: return app.operations.contains("go_home")
        case .speakItem: return screenReader.supportsCursorMove
        case .captionPanel: return screenReader.captionPanel != nil
        case .increaseSpeechRate, .decreaseSpeechRate: return screenReader.speechRate != nil
        case .shortcutList: return true
        default: return false
        }
    }

    /// The platform's reader, or Samsung's own TalkBack when that is the one on this device.
    var screenReaderName: LocalizedStringResource {
        if device.isInstance { return "instance.reader.title" }
        return screenReader.state?.variant == .samsung ? "screen_reader.name.talkback_samsung" : device.platform.screenReaderName
    }
}
